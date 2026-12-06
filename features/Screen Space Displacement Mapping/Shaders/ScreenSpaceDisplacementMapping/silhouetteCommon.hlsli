#ifndef SSDM_SILHOUETTE_COMMON_HLSLI
#define SSDM_SILHOUETTE_COMMON_HLSLI

// Shared by silhouetteScatter.cs.hlsl, silhouetteGather.cs.hlsl, silhouetteWrite.hlsl and debugView.cs.hlsl. Pixel
// coordinates are buffer pixels of the dynamic-resolution render area, addressed like DeferredCompositeCS.

#include "Common/FrameBuffer.hlsli"
#include "Common/SharedData.hlsli"

// Must match ScreenSpaceDisplacementMapping::SilhouetteCB
cbuffer SilhouetteCB : register(b0)
{
	float SilhouetteScale;
	uint MaxSilhouettePixels;
	float EdgeThresholdMin;
	float EdgeThresholdScale;
	float DepthBias;
	float MaxDistance;
	float FadeRange;
	uint TextureSource;       // kTextureSourceMirrored or kTextureSourceEdge
	float StackGap;           // multiple of max(|C|, EdgeThresholdMin) within which a parallel surface just behind an outline is a stacked sheet
	uint MovedPixelCapacity;  // entries the moved-pixel list holds; the write culls entries at or past it
	float2 WriteTargetSize;   // main depth texture's size in pixels, the write pass's viewport
	uint GrazingRelief;       // 1: stones extend over their own plane farther on (ScreenSpaceDisplacementMapping::Settings::ExtendGrazingRelief)
	float3 pad;
};

namespace SSDMSilhouette
{
	static const uint kEmptyClaim = 0xFFFFFFFF;

	// Where an extended pixel takes its colour from (ScreenSpaceDisplacementMapping::Settings::SilhouetteTextureSource)
	static const uint kTextureSourceMirrored = 0;
	static const uint kTextureSourceEdge = 1;

	/// Size of the dynamic-resolution render area in buffer pixels
	float2 RenderSize()
	{
		return SharedData::BufferDim.xy * FrameBuffer::DynamicResolutionParams1.xy;
	}

	bool InRenderArea(int2 pixel)
	{
		return all(pixel >= 0) && all(float2(pixel) < RenderSize());
	}

	/// View-space position of a buffer pixel centre at the given raw depth (view z grows away from the camera)
	float3 ViewPosition(float2 pixel, float rawDepth)
	{
		const float2 uv = (pixel + 0.5) * SharedData::BufferDim.zw * FrameBuffer::DynamicResolutionParams2.xy;
		float4 position = mul(FrameBuffer::CameraProjInverse, float4(2.0 * float2(uv.x, 1.0 - uv.y) - 1.0, rawDepth, 1.0));
		return position.xyz / position.w;
	}

	/// Buffer pixel coordinates (centres at integers) of a view-space position
	float2 ProjectToPixel(float3 viewPosition)
	{
		return FrameBuffer::ViewToUV(viewPosition) * RenderSize() - 0.5;
	}

	/**
	 * Device depth of the point at view depth `viewDepth` on a buffer pixel's ray: the inverse of ViewPosition,
	 * through the same jittered projection whose inverse ViewPosition uses, clamped to the device range. Claims
	 * store the view depth as fp16, whose step is 1 game unit between 1024 and 2048 units and 2 between 2048 and
	 * 4096: enough to hide what lies behind an extension, not the drawn surface's exact depth.
	 */
	float DeviceDepth(float2 pixel, float viewDepth)
	{
		const float3 ray = ViewPosition(pixel, 1.0);
		const float3 position = ray * (viewDepth / ray.z);
		const float4 clip = mul(FrameBuffer::CameraProj, float4(position, 1.0));
		return saturate(clip.z / clip.w);
	}

	/// Claim word: the claiming outline's view depth (fp16, ordered like uint) above, source offset (signed 8-bit x, y) below
	uint PackClaim(float outlineDepth, int2 sourceOffset)
	{
		return (f32tof16(outlineDepth) << 16) | ((uint(sourceOffset.x) & 0xFF) << 8) | (uint(sourceOffset.y) & 0xFF);
	}

	// Cut claims (spec 007 R5) set the top bit, the sign of the fp16 depth, which is never set for a real view
	// depth: every cut sorts after every extension, so a nearer object's extension over the same pixel wins, and
	// cuts still order by depth among themselves.
	static const uint kCutClaimFlag = 0x80000000;

	/// Cut claim word: a joint's pixel inside the object, showing the background pixel at `sourceOffset`
	uint PackCutClaim(float outlineDepth, int2 sourceOffset)
	{
		return PackClaim(outlineDepth, sourceOffset) | kCutClaimFlag;
	}

	bool IsCutClaim(uint claim)
	{
		return (claim & kCutClaimFlag) != 0;
	}

	int2 UnpackSourceOffset(uint claim)
	{
		// Shift each signed byte to the top, then arithmetic-shift back down to sign-extend it
		return int2(int(claim << 16) >> 24, int(claim << 24) >> 24);
	}

	/// View depth a claim was made at: the extension column's depth at the claimed pixel, or a cut's outline depth
	float ClaimDepth(uint claim)
	{
		return f16tof32((claim & ~kCutClaimFlag) >> 16);
	}

	/// View-space width of one pixel at the pixel's depth: the next pixel rebuilt at the centre's raw depth
	float PixelFootprint(Texture2D<float> sceneDepth, int2 pixel, float3 center)
	{
		return length(ViewPosition(float2(pixel + int2(1, 0)), sceneDepth[pixel]) - center);
	}

	/// View depth of a pixel (grows away from the camera)
	float ViewDepth(Texture2D<float> sceneDepth, int2 pixel)
	{
		return ViewPosition(float2(pixel), sceneDepth[pixel]).z;
	}

	/// Pixel `steps` pixels from `pixel` along a screen direction, rounded to the nearest centre
	int2 PixelAlong(int2 pixel, float2 direction, float steps)
	{
		return int2(floor(float2(pixel) + direction * steps + 0.5));
	}

	// Steepest surface, as the tangent of the angle between its normal and the line of sight, whose neighbouring
	// pixels count as one surface by the size of their depth step alone (about 7 degrees from the line of sight);
	// steeper surfaces must pass PlanarSide
	static const float kSurfaceSlopeLimit = 8.0;

	// Largest change of the raw-depth step between two consecutive pixels, as a fraction of the step, for three
	// pixels to count as one plane (PlanarSide)
	static const float kPlanarityTolerance = 0.125;
	// Absolute allowance on that change for depth quantization: about 4 steps of a 24-bit depth buffer
	static const float kPlanarityEpsilon = 1.0 / 4194304.0;
	// Allowance, per game unit of distance from an outline point, for the error of a normal rebuilt from depth
	// (about 1.8 degrees, ContinuesPlane)
	static const float kPlaneSlack = 1.0 / 32.0;

	/**
	 * Whether `pixel` and the next two pixels towards `side` lie on one plane, however steeply it is seen.
	 *
	 * Under a perspective projection the raw device depth of a plane is an affine function of the screen
	 * position, so on one plane the raw-depth steps between consecutive pixels are equal up to quantization, at
	 * any angle and any distance. A depth discontinuity, a structure narrower than two pixels or a strongly
	 * curved surface changes the step by far more than kPlanarityTolerance of it. False when either pixel lies
	 * outside the render area or is sky.
	 */
	bool PlanarSide(Texture2D<float> sceneDepth, int2 pixel, int2 side)
	{
		const int2 next = pixel + side;
		const int2 beyond = pixel + 2 * side;
		if (!InRenderArea(next) || !InRenderArea(beyond))
			return false;
		const float r0 = sceneDepth[pixel];
		const float r1 = sceneDepth[next];
		const float r2 = sceneDepth[beyond];
		if (max(r0, max(r1, r2)) >= 1.0)
			return false;
		return abs(r2 - 2.0 * r1 + r0) <= kPlanarityTolerance * abs(r1 - r0) + kPlanarityEpsilon;
	}

	/**
	 * Geometric normal from depth. Per axis, a side (the neighbour one pixel away) is accepted when it lies on the
	 * pixel's surface, and of the accepted sides the one with the smaller depth step wins. Returns false when an
	 * axis has no accepted side: the pixel sits on a structure thinner than two pixels, on strongly curved
	 * geometry, or at a depth discontinuity on both sides, where extruding would follow a meaningless direction.
	 *
	 * Neighbours on one plane differ in depth by about the pixel's width times the tangent of the surface's angle
	 * to the line of sight, which grows with distance and without bound as the surface turns edge-on. A side is
	 * accepted:
	 * - when its step is at most kSurfaceSlopeLimit pixel widths, with the Outline Depth Gap as its minimum, so
	 *   distant surfaces seen at an angle are recognised;
	 * - when both sides of the axis fail that, if it and the pixel beyond it continue the pixel's plane
	 *   (PlanarSide). This keeps a wall seen within about 7 degrees of its plane, such as the far stretch of a
	 *   corridor wall at any distance, and a normal built from neighbours on the true plane is exact however long
	 *   the step. Only those pixels read the extra depths.
	 */
	bool ReconstructNormal(Texture2D<float> sceneDepth, int2 pixel, float3 center, out float3 normal)
	{
		const float sameSurface = max(EdgeThresholdMin, kSurfaceSlopeLimit * PixelFootprint(sceneDepth, pixel, center));

		const float3 right = ViewPosition(float2(pixel + int2(1, 0)), sceneDepth[pixel + int2(1, 0)]);
		const float3 left = ViewPosition(float2(pixel - int2(1, 0)), sceneDepth[pixel - int2(1, 0)]);
		const float3 down = ViewPosition(float2(pixel + int2(0, 1)), sceneDepth[pixel + int2(0, 1)]);
		const float3 up = ViewPosition(float2(pixel - int2(0, 1)), sceneDepth[pixel - int2(0, 1)]);

		const float stepRight = abs(right.z - center.z);
		const float stepLeft = abs(center.z - left.z);
		const float stepDown = abs(down.z - center.z);
		const float stepUp = abs(center.z - up.z);

		bool rightOn = stepRight <= sameSurface;
		bool leftOn = stepLeft <= sameSurface;
		bool downOn = stepDown <= sameSurface;
		bool upOn = stepUp <= sameSurface;
		[branch] if (!rightOn && !leftOn)
		{
			rightOn = PlanarSide(sceneDepth, pixel, int2(1, 0));
			leftOn = PlanarSide(sceneDepth, pixel, int2(-1, 0));
		}
		[branch] if (!downOn && !upOn)
		{
			downOn = PlanarSide(sceneDepth, pixel, int2(0, 1));
			upOn = PlanarSide(sceneDepth, pixel, int2(0, -1));
		}

		const bool useRight = rightOn && (!leftOn || stepRight < stepLeft);
		const bool useDown = downOn && (!upOn || stepDown < stepUp);
		const float3 dx = useRight ? right - center : center - left;
		const float3 dy = useDown ? down - center : center - up;

		const float3 crossed = cross(dy, dx);
		const float crossedLength = length(crossed);
		// Degenerate neighbourhood (equal positions): extrude towards the camera, which projects to a point
		normal = crossedLength > 1e-6 ? crossed / crossedLength : normalize(-center);
		normal = dot(normal, -center) < 0.0 ? -normal : normal;

		return (rightOn || leftOn) && (downOn || upOn);
	}

	/**
	 * Whether a surface pixel forms an outline, and which way the outline faces on screen (spec 007 R2).
	 *
	 * A pixel forms an outline when some of its 8 neighbours lie past a depth jump (farther than its view
	 * depth by more than outlineGap, see OutlineGap): the background beyond the surface's end. `direction` is the
	 * normalised sum of the offsets to every such background pixel in the 5x5 window around it, the outline's
	 * screen normal pointing at the background; the wider window gives neighbouring outline pixels of a
	 * stair-stepped outline one shared direction (spec 008 R5), while membership stays on the 8 neighbours so
	 * interior pixels two away from the edge are not outline pixels. Window pixels outside the render area are
	 * skipped (under dynamic resolution the texture beyond it holds stale data). Returns false when no
	 * neighbour is background, or when they lie on opposite sides (the sum nearly cancels: a structure thin
	 * enough to have no outward side).
	 */
	bool OutlineDirection(Texture2D<float> sceneDepth, int2 pixel, float centerDepth, float outlineGap, out float2 direction)
	{
		float2 sum = 0.0;
		bool outline = false;
		[unroll] for (int y = -2; y <= 2; ++y)
		{
			[unroll] for (int x = -2; x <= 2; ++x)
			{
				const int2 neighbour = pixel + int2(x, y);
				if ((x != 0 || y != 0) && InRenderArea(neighbour) && ViewDepth(sceneDepth, neighbour) - centerDepth > outlineGap) {
					sum += float2(x, y);
					outline = outline || (abs(x) <= 1 && abs(y) <= 1);
				}
			}
		}
		const float sumLength = length(sum);
		direction = sumLength > 0.0 ? sum / sumLength : float2(0.0, 0.0);
		return outline && sumLength >= 0.5;
	}

	/**
	 * How far, in pixels, an outline point moves across the outline: its signed contour height over the
	 * width of one pixel at its depth. This is the length a real relief column has on screen where the
	 * surface is seen along its length; elsewhere the visible face's relief stands in for the hidden side.
	 */
	float ContourPixels(float contourHeight, float footprint)
	{
		return contourHeight / max(footprint, 1e-4);
	}

	/**
	 * How an outline point moves (spec 007 R9, R11): .xy = screen vector in pixels, .z = view depth of its tip.
	 *
	 * The relief column from `basePoint` along the surface normal, `contourHeight` long, projects to a screen
	 * vector whose length grows from 0 (surface seen head-on) to about |contourPixels| (seen along its length).
	 * That ratio weights a blend between the column and `contourPixels` pixels across the outline at the
	 * outline's depth: on a surface seen at an angle or receding into the screen the point moves as the real
	 * column does, so a stone keeps its own slant and shape; seen head-on, the visible face's relief stands in
	 * across the outline (clarified option A); in between, the result changes continuously with the view.
	 * A joint keeps only the column's part across the outline that points inwards, since its cut runs along
	 * the outline's normal. The length never exceeds |contourPixels|, the relief's height drawn at its distance.
	 * The tip's depth is measured from the polygon point; stones shift it to the drawn surface (DrawnDepth).
	 */
	float3 ContourVector(int2 pixel, float3 basePoint, float3 normal, float contourHeight, float contourPixels, float2 outward)
	{
		const float3 tip = basePoint + normal * contourHeight;
		const float fullLength = max(abs(contourPixels), 1e-4);
		float2 column = 0.0;
		float weight = 0.0;
		if (tip.z > 1.0) {
			column = ProjectToPixel(tip) - float2(pixel);
			weight = saturate(length(column) / fullLength);
		}
		if (contourPixels < 0.0)
			column -= outward * max(dot(column, outward), 0.0);

		float2 contour = lerp(outward * contourPixels, column, weight);
		const float contourLength = length(contour);
		if (contourLength > fullLength)
			contour *= fullLength / contourLength;
		return float3(contour, lerp(basePoint.z, tip.z, weight));
	}

	/// Whether a pixel at view depth `depth` lies past the outline of a surface at `outlineDepth`: background, not a nearer object or the surface itself
	bool IsBackgroundDepth(float depth, float outlineDepth, float outlineGap)
	{
		return depth > outlineDepth + DepthBias && depth - outlineDepth > outlineGap;
	}

	/**
	 * View depth of the surface the parallax drew at a pixel: the polygon's depth moved by the pixel's depth offset
	 * (Masks2.y) along the pixel's ray. Kept at least 1 game unit: the claim word stores the depth as fp16, whose
	 * sign bit is kCutClaimFlag, so a depth at or below 0 would read as a cut.
	 */
	float DrawnDepth(float polygonDepth, float depthOffset)
	{
		return max(polygonDepth + depthOffset, 1.0);
	}

	/// View depth of a stone's column `step` pixels along its walk of `reach` pixels, from the drawn surface at the outline (`startDepth`) to the tip
	float ColumnDepth(float step, float reach, float startDepth, float tipDepth)
	{
		return lerp(startDepth, tipDepth, saturate(step / max(reach, 1.0)));
	}

	// Near range, in game units of view depth, within which an extension shorter than a pixel is drawn solid or
	// not at all, and the range over which it slides to partial coverage beyond it (spec 008 FR-004). Fixed
	// tuning constants, not settings.
	static const float kSolidRange = 1500.0;
	static const float kSolidBlend = 500.0;

	/**
	 * Probability that an extension `reach` pixels long (below one) claims its first pixel this frame. Within
	 * kSolidRange it is solid when it covers at least half its pixel and absent otherwise, as rounding does for
	 * longer extensions, so nothing blinks near the camera. Beyond kSolidRange + kSolidBlend it is `reach`, so
	 * temporal AA resolves far relief to that fraction of the pixel and it fades in continuously (spec 006).
	 * In between the probability slides continuously, so no boundary shows.
	 */
	float SubPixelClaimProbability(float reach, float viewDepth)
	{
		return lerp(reach >= 0.5 ? 1.0 : 0.0, reach, saturate((viewDepth - kSolidRange) / kSolidBlend));
	}

	// Inset, in pixels, that keeps the two band samples of an axis-aligned outline off the rounding tie of
	// floor(x + 0.5), so they land on one pixel instead of widening the column by a pixel on one side
	static const float kBandInset = 1.0 / 64.0;

	/**
	 * Half the width of the band a stone's column claims at each step: half the spacing between neighbouring
	 * outline pixels along the outline, w = 1 / max(|tangent.x|, |tangent.y|) (1 on axis-aligned outlines, √2
	 * on diagonals), less kBandInset. Neighbouring columns then tile the extended area without holes, whatever
	 * the outline's slope; on diagonals the samples reach the pixel two parallel one-pixel columns skip.
	 */
	float BandHalfWidth(float2 tangent)
	{
		return 0.5 / max(max(abs(tangent.x), abs(tangent.y)), 1e-3) - kBandInset;
	}

	/// Pixel at `step` pixels along a column from `source`, moved by `offset` across it, rounded to the nearest centre
	int2 BandPixel(int2 source, float2 direction, float step, float2 offset)
	{
		return int2(floor(float2(source) + direction * step + offset + 0.5));
	}

	// Fraction of the Outline Depth Gap a parallel surface must lie off the outline's plane to be another sheet
	// rather than the same surface continuing: above the plane error of a normal rebuilt from depth a few pixels
	// along a grazing wall, below the thickness of a tile or plank
	static const float kStackMinOffset = 0.25;

	/**
	 * Whether the background just past a stone's outline is a parallel sheet right behind it (spec 007 R3):
	 * overlapping tiles, shingles or planks, where extending the tip would make it longer and repeat it on the
	 * row below. One depth layer cannot measure thickness, but a surface parallel to the outline's and closer
	 * behind it than StackGap times the relief (or the Outline Depth Gap) marks stacked sheets; walls against
	 * the sky, distant buildings or the ground do not. Nor does the same surface continuing on its own plane (a
	 * wall seen along its length, R10): a sheet lies at least kStackMinOffset of the Outline Depth Gap off the
	 * plane. False near the render area's edge, where the background's normal cannot be rebuilt.
	 */
	bool IsStackedSheet(Texture2D<float> sceneDepth, int2 background, float3 basePoint, float3 normal, float contourHeight)
	{
		if (any(background < 1) || any(float2(background) >= RenderSize() - 1.0))
			return false;
		const float3 behind = ViewPosition(float2(background), sceneDepth[background]);
		const float planeDistance = abs(dot(behind - basePoint, normal));
		if (planeDistance >= StackGap * max(abs(contourHeight), EdgeThresholdMin) || planeDistance <= kStackMinOffset * EdgeThresholdMin)
			return false;
		float3 behindNormal;
		return ReconstructNormal(sceneDepth, background, behind, behindNormal) && dot(behindNormal, normal) > 0.9;
	}

	/**
	 * Whether a position rebuilt from the depth buffer is the outline's own surface continuing (a wall seen along its
	 * length, whose farther stretch lies past the outline by depth alone) rather than something past the surface's
	 * end. It lies within kStackMinOffset of the Outline Depth Gap of the plane through `basePoint` with `normal`,
	 * plus kPlaneSlack per game unit of distance from `basePoint` for the error of a normal rebuilt from depth.
	 */
	bool ContinuesPlane(float3 position, float3 basePoint, float3 normal)
	{
		const float3 offset = position - basePoint;
		return abs(dot(offset, normal)) <= max(kStackMinOffset * EdgeThresholdMin, kPlaneSlack * length(offset));
	}

	// Slope, as the view-depth step between neighbouring pixels over the width of one pixel (about the tangent of
	// the angle between the surface's normal and the line of sight), from which a stone's own plane farther on
	// counts as its background at any distance while GrazingRelief is set: about 63 degrees from facing the camera.
	// There the height cap of the scatter (half the depth step) lets a stone reach about one pixel, and it grows
	// with the slope.
	static const float kOwnPlaneSlope = 2.0;

	/**
	 * Smallest view-depth step past which a pixel on a stone's own plane farther on is its background
	 * (IsStoneBackground, only while GrazingRelief is set), for a stone pixel whose pixel width is `footprint`:
	 * kOwnPlaneSlope pixel widths, so the rule follows the angle at which the surface is seen and not its distance
	 * (near the camera a grazing wall's steps are a fraction of a game unit), and never more than the Outline Depth
	 * Gap and DepthBias, the step that counts at any slope far away. Whatever GrazingRelief says, it is also the
	 * threshold of the HasFartherNeighbour pre-check and bounds the column's depth bias in ColumnCovers, which act
	 * at real outlines too.
	 */
	float OwnPlaneStep(float footprint)
	{
		return min(max(EdgeThresholdMin, DepthBias), kOwnPlaneSlope * footprint);
	}

	/**
	 * Whether a position rebuilt from depth lies past a stone's outline at `basePoint` (spec 012 R2, spec 015 R2).
	 *
	 * Without GrazingRelief (Extend Relief on Grazing Surfaces off, the default) only what lies past the stone's
	 * relief counts: farther than the outline by more than DepthBias and `outlineGap` (StoneOutlineGap: a surface
	 * lying within the stone's own height behind it is not one it extends over), and not on the stone's own plane
	 * farther on (ContinuesPlane), at any depth step. A wall seen along its length then never counts as its own
	 * background, near or far, so a stone extends only past where its surface really ends, as joints already cut
	 * only there, and parallax alone draws the surface's face.
	 *
	 * With GrazingRelief, either past the stone's relief as above but on any plane, or on the stone's own plane
	 * farther on by more than `planeStep` (OwnPlaneStep). On its own plane every pixel of a stone takes the step
	 * its low rim already takes, so its tallest pixels act wherever its rim does; the column's depth test decides
	 * what the stone hides there. Stones then extend over the surface behind them, an aesthetic choice that gives
	 * them the volume parallax flattens at grazing angles.
	 */
	bool IsStoneBackground(float3 position, float3 basePoint, float3 normal, float outlineGap, float planeStep)
	{
		const float depthStep = position.z - basePoint.z;
		const bool pastRelief = depthStep > DepthBias && depthStep > outlineGap;
		const bool ownPlane = ContinuesPlane(position, basePoint, normal);
		return GrazingRelief != 0 ? (pastRelief || (depthStep > planeStep && ownPlane)) : (pastRelief && !ownPlane);
	}

	/**
	 * Whether some 8-neighbour of a stone pixel lies farther than it by more than `planeStep` (OwnPlaneStep), the
	 * smallest step IsStoneBackground accepts with GrazingRelief (without it the smallest is larger, so the test
	 * stays conservative), so a pixel without such a neighbour is no stone outline, and
	 * pixels inside surfaces seen at moderate angles leave after these 8 taps, before their normal is rebuilt.
	 */
	bool HasFartherNeighbour(Texture2D<float> sceneDepth, int2 pixel, float centerDepth, float planeStep)
	{
		const float threshold = planeStep;
		[unroll] for (int y = -1; y <= 1; ++y)
		{
			[unroll] for (int x = -1; x <= 1; ++x)
			{
				const int2 neighbour = pixel + int2(x, y);
				if ((x != 0 || y != 0) && InRenderArea(neighbour) && ViewDepth(sceneDepth, neighbour) - centerDepth > threshold)
					return true;
			}
		}
		return false;
	}

	/**
	 * OutlineDirection for a stone pixel, with IsStoneBackground (`outlineGap`, `planeStep`) as the background test:
	 * the same 5x5 window, render-area skip, membership on the 8 neighbours and cancellation rule. `largestStep` is
	 * the largest view-depth
	 * step from `basePoint` to a background 8-neighbour (0 when there is none), from which the scatter caps the
	 * stone's height (spec 012 R2).
	 */
	bool StoneOutlineDirection(Texture2D<float> sceneDepth, int2 pixel, float3 basePoint, float3 normal, float outlineGap, float planeStep, out float2 direction, out float largestStep)
	{
		float2 sum = 0.0;
		bool outline = false;
		largestStep = 0.0;
		[unroll] for (int y = -2; y <= 2; ++y)
		{
			[unroll] for (int x = -2; x <= 2; ++x)
			{
				const int2 neighbour = pixel + int2(x, y);
				[branch] if ((x != 0 || y != 0) && InRenderArea(neighbour))
				{
					const float3 position = ViewPosition(float2(neighbour), sceneDepth[neighbour]);
					if (IsStoneBackground(position, basePoint, normal, outlineGap, planeStep)) {
						sum += float2(x, y);
						if (abs(x) <= 1 && abs(y) <= 1) {
							outline = true;
							largestStep = max(largestStep, position.z - basePoint.z);
						}
					}
				}
			}
		}
		const float sumLength = length(sum);
		direction = sumLength > 0.0 ? sum / sumLength : float2(0.0, 0.0);
		return outline && sumLength >= 0.5;
	}

	/**
	 * Drawn-surface offset (Masks2.y) a stone's column takes at its outline pixel (spec 012 R5): at most what the
	 * relief can move the surface along the line of sight there, EdgeThresholdScale times the contour height (as
	 * in the outline gap) times the cosine between the surface normal and the view ray. Facing the camera the
	 * drawn offset passes unchanged. As the face turns edge-on, the material shortens its parallax shift, so the
	 * offset it reports measures the shift along the surface rather than the relief along the pixel's ray; the
	 * bound falls to 0 and the column starts at the polygon's depth. It changes continuously with the view.
	 */
	float ColumnDepthOffset(float depthOffset, float3 basePoint, float3 normal, float contourHeight)
	{
		const float bound = abs(dot(normal, normalize(basePoint))) * EdgeThresholdScale * max(abs(contourHeight), EdgeThresholdMin);
		return clamp(depthOffset, -bound, bound);
	}

	/**
	 * Whether a stone's column covers the pixel at view position `position` (spec 001 R3): the column passes in
	 * front of what is there, by DepthBias or, nearer the camera where depth is finer, by `planeStep`
	 * (OwnPlaneStep) when that is smaller, and what is there lies past the outline (IsStoneBackground) rather
	 * than on the stone's own surface within the Outline Depth Gap, or, without GrazingRelief, on its own plane
	 * farther on. Pixels the column passes behind (a nearer object) or over its own surface are not covered, and
	 * the walk goes on. `basePoint` is the outline's polygon
	 * point, which its neighbours in the depth buffer are compared with.
	 */
	bool ColumnCovers(float3 position, float columnDepth, float3 basePoint, float3 normal, float outlineGap, float planeStep)
	{
		return position.z > columnDepth + min(DepthBias, planeStep) && IsStoneBackground(position, basePoint, normal, outlineGap, planeStep);
	}

	/**
	 * Whether a stone's column walk claims any pixel (the scatter's walk without claiming): at each step, either
	 * sample of the band across the column (BandHalfWidth along `tangent`, the outline's tangent).
	 */
	bool ColumnClaimsAny(Texture2D<float> sceneDepth, int2 source, float2 direction, float2 tangent, float steps, float reach, float3 basePoint, float3 normal, float startDepth, float tipDepth, float outlineGap, float planeStep)
	{
		const float2 bandOffset = tangent * BandHalfWidth(tangent);
		[loop] for (float k = 1.0; k <= steps; k += 1.0)
		{
			const int2 targetA = BandPixel(source, direction, k, -bandOffset);
			const int2 targetB = BandPixel(source, direction, k, bandOffset);
			const bool insideA = InRenderArea(targetA);
			const bool insideB = InRenderArea(targetB);
			if (!insideA && !insideB)
				return false;
			const float columnDepth = ColumnDepth(k, reach, startDepth, tipDepth);
			if (insideA && ColumnCovers(ViewPosition(float2(targetA), sceneDepth[targetA]), columnDepth, basePoint, normal, outlineGap, planeStep))
				return true;
			if (insideB && ColumnCovers(ViewPosition(float2(targetB), sceneDepth[targetB]), columnDepth, basePoint, normal, outlineGap, planeStep))
				return true;
		}
		return false;
	}

	/**
	 * Whether a joint's cut of `length` pixels would leave the object (spec 007 R5 thin guard). The cut covers the
	 * outline pixel and `length - 1` pixels inwards, so the guard walks `length` pixels inwards from the outline:
	 * the cut's inner pixels and one past its inner edge, which must still be the object. A pixel outside the
	 * render area, or a depth jump larger than `outlineGap` between consecutive pixels onto a point off the
	 * outline's plane (`basePoint`, `normal`), means the object ends (it is thinner than the cut) or something
	 * nearer covers it, so the cut is skipped rather than splitting a pole or a trim. Consecutive pixels are
	 * compared, not each with the outline, so a surface seen at a grazing angle, whose depth changes steadily, is
	 * not mistaken for an end; a jump that stays on the outline's plane (a wall seen along its length, whose steps
	 * outgrow any gap) is not one either (ContinuesPlane).
	 */
	bool CutIsThin(Texture2D<float> sceneDepth, int2 pixel, float2 direction, uint length, float centerDepth, float outlineGap, float3 basePoint, float3 normal)
	{
		float previousDepth = centerDepth;
		[loop] for (uint j = 1; j <= length; ++j)
		{
			const int2 inside = PixelAlong(pixel, -direction, float(j));
			if (!InRenderArea(inside))
				return true;
			const float3 position = ViewPosition(float2(inside), sceneDepth[inside]);
			if (abs(position.z - previousDepth) > outlineGap && !ContinuesPlane(position, basePoint, normal))
				return true;
			previousDepth = position.z;
		}
		return false;
	}

	/**
	 * Smallest depth jump that marks a stone's outline against a background other than its own surface (spec 007
	 * R10): the Outline Depth Gap scaled with the relief, so a stone does not extend over a surface lying within
	 * its own height behind it. Its own plane farther on, on a surface seen at a grazing angle, counts past the
	 * smaller OwnPlaneStep (IsStoneBackground), so each stone extends over the stretch of wall behind it, as it
	 * would hide it in reality, from the camera to the wall's far end.
	 */
	float StoneOutlineGap(float contourHeight)
	{
		return max(EdgeThresholdMin, EdgeThresholdScale * abs(contourHeight));
	}

	/**
	 * Smallest depth jump that marks a joint's outline (spec 007 R2): StoneOutlineGap, and never less than the
	 * depth step between neighbours of one surface seen at a grazing angle (kSurfaceSlopeLimit pixel widths), so
	 * a wall seen at a moderate angle is not taken for a row of outlines. Seen within about 7 degrees of its
	 * plane, a wall's steps outgrow this gap and its joint pixels do form outlines; the scatter keeps those from
	 * cutting across the wall's face by the plane rule (ContinuesPlane: their background is the same wall
	 * farther on), so they cut only at the wall's far edge.
	 */
	float OutlineGap(float contourHeight, float footprint)
	{
		return max(StoneOutlineGap(contourHeight), kSurfaceSlopeLimit * footprint);
	}

	/**
	 * An outline pixel's contour height averaged along the outline (spec 008 R5), so a stone extends as one
	 * block instead of a comb of lengths from its texture's fine relief.
	 *
	 * The neighbours lie at ±1 and ±2 outline-pixel spacings along the outline's tangent (whole spacings keep
	 * them on distinct pixels on diagonals). One counts when it is inside the render area and not sky, has a
	 * contour height of the same sign, lies on the same surface (within the grazing-surface tolerance of
	 * OutlineGap, scaled with its distance, since a wall seen along its length changes depth quickly along its
	 * own outline) and is itself on the outline (the pixel one step outwards from it is background: for a stone
	 * by IsStoneBackground from the neighbour, with the centre's `normal` and OwnPlaneStep; for a joint by depth alone). Its weight
	 * falls with its height's difference from the centre's, so a stone keeps its step against a lower stone,
	 * and the sign test keeps its edge against a joint sharp. The centre has weight 1.
	 */
	float SmoothedContour(Texture2D<float> sceneDepth, Texture2D<float4> masks2, int2 pixel, float contour, float centerDepth, float footprint, float2 outward, float3 normal, float outlineGap)
	{
		const float2 tangent = float2(-outward.y, outward.x);
		const float spacing = 1.0 / max(max(abs(tangent.x), abs(tangent.y)), 1e-3);
		const float scale = 0.5 * max(abs(contour), EdgeThresholdMin);
		const float offsets[4] = { -2.0, -1.0, 1.0, 2.0 };
		float sum = contour;
		float weights = 1.0;
		[unroll] for (int i = 0; i < 4; ++i)
		{
			const int2 neighbour = PixelAlong(pixel, tangent, offsets[i] * spacing);
			if (!InRenderArea(neighbour))
				continue;
			const float rawDepth = sceneDepth[neighbour];
			if (rawDepth >= 1.0)
				continue;
			const float3 position = ViewPosition(float2(neighbour), rawDepth);
			const float depth = position.z;
			const float neighbourContour = masks2[neighbour].z * SilhouetteScale * saturate((MaxDistance - depth) / max(FadeRange, 1.0));
			if (neighbourContour == 0.0 || sign(neighbourContour) != sign(contour))
				continue;
			if (abs(depth - centerDepth) > max(outlineGap, kSurfaceSlopeLimit * footprint * abs(offsets[i]) * spacing))
				continue;
			const int2 probe = PixelAlong(neighbour, outward, 1.0);
			if (!InRenderArea(probe))
				continue;
			const float3 probePosition = ViewPosition(float2(probe), sceneDepth[probe]);
			const bool probeIsBackground = contour > 0.0 ? IsStoneBackground(probePosition, position, normal, outlineGap, OwnPlaneStep(footprint)) : IsBackgroundDepth(probePosition.z, depth, outlineGap);
			if (!probeIsBackground)
				continue;
			const float difference = (neighbourContour - contour) / scale;
			const float weight = 1.0 / (1.0 + difference * difference);
			sum += neighbourContour * weight;
			weights += weight;
		}
		return sum / weights;
	}

	// Why ColourSource chose its pixel (the Coverage debug view colours extensions by it)
	static const uint kColourMirrored = 0;     // the mirrored pixel, on the surface's plane
	static const uint kColourEdgeSetting = 1;  // the outline pixel: the Edge texture source is selected
	static const uint kColourOutside = 2;      // the outline pixel: the mirror lies outside the render area, no on-plane span
	static const uint kColourOffPlane = 3;     // the outline pixel: the mirror is off the surface's plane, no on-plane span
	static const uint kColourReflected = 4;    // folded inside the on-plane span along the mirror line

	/// Probes ColourSource's binary search takes for the on-plane span along the mirror line (span to 1/128 of the distance)
	static const uint kReflectSearchSteps = 7;

	/**
	 * Pixel whose colour an extended pixel shows (research R2/R3 of spec 003, R3 of spec 012, R6 of spec 014).
	 *
	 * Mirrored: the pixel at the same distance d inside the outline as `target` lies outside it,
	 * mirror = source + (source - target), so the extension continues the surface's own texture at 1:1 density.
	 * It is used when it is inside the render area and on the plane of `source`'s surface. The gather reads
	 * its values before anything is moved, so a mirror claimed by another extension still shows what the scene
	 * drew there: on a surface seen along its length, nearer stones extend over the mirror, which is
	 * still this stone's surface. The plane test refuses background and other objects; rather than a view-depth
	 * difference, it keeps working on surfaces seen at grazing angles, where depth changes quickly along the
	 * surface, and it allows kPlaneSlack per game unit of distance for the error of a normal rebuilt from depth,
	 * since one pixel spans many units of a grazing face.
	 *
	 * When the mirror fails the plane test or lies outside the render area, a binary search (kReflectSearchSteps
	 * probes, the same test) finds the on-plane span L along the mirror line, from `source` inward, and d is folded
	 * into [0, L] as a triangle wave of period 2L: the texture is reflected back and forth inside the part of the
	 * surface that stays on its plane, so a narrow face or a face cut by the view still gives texture rather than
	 * a stripe. The search assumes the line leaves the plane once; a pixel past a gap in the face counts as off.
	 * Only when L is under one pixel, or when TextureSource is Edge, is the extension's own outline pixel `source`
	 * returned. `reason` says which case applied. `source` always has a valid normal: the scatter only extends
	 * outlines where ReconstructNormal succeeds, and never on the render area's one-pixel frame.
	 */
	int2 ColourSource(int2 target, int2 source, Texture2D<float> sceneDepth, Texture2D<float4> masks2, out uint reason)
	{
		reason = kColourEdgeSetting;
		int2 result = source;
		[branch] if (TextureSource == kTextureSourceMirrored)
		{
			const float3 basePoint = ViewPosition(float2(source), sceneDepth[source]);
			float3 normal;
			ReconstructNormal(sceneDepth, source, basePoint, normal);
			const float minThreshold = max(EdgeThresholdMin, EdgeThresholdScale * abs(masks2[source].z) * SilhouetteScale);
			const int2 mirror = source + (source - target);
			reason = kColourOutside;
			// Nested condition: the load at `mirror` must follow the bounds check
			[branch] if (InRenderArea(mirror))
			{
				const float3 offset = ViewPosition(float2(mirror), sceneDepth[mirror]) - basePoint;
				reason = abs(dot(offset, normal)) <= max(minThreshold, kPlaneSlack * length(offset)) ? kColourMirrored : kColourOffPlane;
			}
			if (reason == kColourMirrored) {
				result = mirror;
			} else {
				const float2 inward = float2(source - target);
				const float distance = length(inward);
				const float2 direction = inward / max(distance, 1e-4);
				float onPlane = 0.0;
				float offPlane = distance;
				[loop] for (uint i = 0; i < kReflectSearchSteps; ++i)
				{
					const float middle = 0.5 * (onPlane + offPlane);
					const int2 probe = source + int2(round(direction * middle));
					bool probeOnPlane = false;
					[branch] if (InRenderArea(probe))
					{
						const float3 offset = ViewPosition(float2(probe), sceneDepth[probe]) - basePoint;
						probeOnPlane = abs(dot(offset, normal)) <= max(minThreshold, kPlaneSlack * length(offset));
					}
					if (probeOnPlane)
						onPlane = middle;
					else
						offPlane = middle;
				}
				[branch] if (onPlane >= 1.0)
				{
					// Triangle wave: distance folded into [0, onPlane]
					float folded = fmod(distance, 2.0 * onPlane);
					folded = folded > onPlane ? 2.0 * onPlane - folded : folded;
					result = source + int2(round(direction * folded));
					reason = kColourReflected;
				}
			}
		}
		return result;
	}

	/**
	 * One pixel the silhouettes move this frame, 56 bytes: appended by silhouetteGather.cs.hlsl from the unmoved
	 * G-buffer and written back by silhouetteWrite.hlsl. Every field round-trips exactly to its target's format:
	 * a: target pixel (x low 16 bits, y high), device depth (asuint), Main RG and BA (fp16 pairs)
	 * b: motion vector (fp16 pair), normal/roughness and albedo (10:10:10:2 unorm bits), specular RG
	 * c: specular B, reflectance RG, reflectance B, Masks RG (R11G11B10 floats are exact in fp16)
	 * d: Masks B, Masks2 .x and .w (.y and .z are written back as 0)
	 */
	struct MovedPixel
	{
		uint4 a;
		uint4 b;
		uint4 c;
		uint2 d;
	};

	/// The values a moved pixel takes, unpacked
	struct MovedPixelValues
	{
		uint2 target;
		float depth;
		float4 main;
		float2 motion;
		float4 normalRoughness;
		float4 albedo;
		float3 specular;
		float3 reflectance;
		float3 masks;
		float4 masks2;
	};

	/// Two floats as an fp16 pair, x in the low half
	uint PackHalf2(float2 value)
	{
		return f32tof16(value.x) | (f32tof16(value.y) << 16);
	}

	/// Inverse of PackHalf2
	float2 UnpackHalf2(uint packed)
	{
		return float2(f16tof32(packed & 0xFFFF), f16tof32(packed >> 16));
	}

	/// A value read from an R10G10B10A2_UNORM target as its bits, so writing it back restores the same texel
	uint PackUnorm1010102(float4 value)
	{
		const uint3 rgb = uint3(round(saturate(value.rgb) * 1023.0));
		const uint a = uint(round(saturate(value.a) * 3.0));
		return rgb.r | (rgb.g << 10) | (rgb.b << 20) | (a << 30);
	}

	/// Inverse of PackUnorm1010102
	float4 UnpackUnorm1010102(uint packed)
	{
		return float4(uint3(packed, packed >> 10, packed >> 20) & 1023, packed >> 30) / float4(1023.0, 1023.0, 1023.0, 3.0);
	}

	/// Packs a moved pixel's values; mirrored by UnpackMovedPixel
	MovedPixel PackMovedPixel(MovedPixelValues values)
	{
		MovedPixel entry;
		entry.a = uint4(values.target.x | (values.target.y << 16), asuint(values.depth), PackHalf2(values.main.rg), PackHalf2(values.main.ba));
		entry.b = uint4(PackHalf2(values.motion), PackUnorm1010102(values.normalRoughness), PackUnorm1010102(values.albedo), PackHalf2(values.specular.rg));
		entry.c = uint4(PackHalf2(float2(values.specular.b, 0.0)), PackHalf2(values.reflectance.rg), PackHalf2(float2(values.reflectance.b, 0.0)), PackHalf2(values.masks.rg));
		entry.d = uint2(PackHalf2(float2(values.masks.b, 0.0)), PackHalf2(values.masks2.xw));
		return entry;
	}

	/// Unpacks a moved pixel; Masks2 comes back as (x, 0, 0, w)
	MovedPixelValues UnpackMovedPixel(MovedPixel entry)
	{
		MovedPixelValues values;
		values.target = uint2(entry.a.x & 0xFFFF, entry.a.x >> 16);
		values.depth = asfloat(entry.a.y);
		values.main = float4(UnpackHalf2(entry.a.z), UnpackHalf2(entry.a.w));
		values.motion = UnpackHalf2(entry.b.x);
		values.normalRoughness = UnpackUnorm1010102(entry.b.y);
		values.albedo = UnpackUnorm1010102(entry.b.z);
		values.specular = float3(UnpackHalf2(entry.b.w), UnpackHalf2(entry.c.x).x);
		values.reflectance = float3(UnpackHalf2(entry.c.y), UnpackHalf2(entry.c.z).x);
		values.masks = float3(UnpackHalf2(entry.c.w), UnpackHalf2(entry.d.x).x);
		const float2 masks2XW = UnpackHalf2(entry.d.y);
		values.masks2 = float4(masks2XW.x, 0.0, 0.0, masks2XW.y);
		return values;
	}
}

#endif  // SSDM_SILHOUETTE_COMMON_HLSLI
