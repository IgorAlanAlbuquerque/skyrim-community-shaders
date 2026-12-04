// Screen Space Displacement Mapping silhouettes, pass 1 of 3.
//
// Only pixels that form an outline act. Each moves the outline by its signed relief contour height C
// (Masks2.z), averaged with its neighbours ±1 and ±2 pixels along the outline on the same surface and side
// (SSDMSilhouette::SmoothedContour), at most C over the width of one pixel at its depth; its direction comes
// from the background in its 5x5 neighbourhood, so a stone extends as one block of one length and direction.
// Stones (C > 0) extend it outwards, joints (C < 0) cut it inwards. Interior pixels never reach the outline,
// so joints stay where the mesh puts them or recess, and an outline is never raised as a whole. For stones,
// the farther stretch of a wall seen along its length counts as past the outline, so each stone covers the
// wall behind it as it would in reality; joints cut only where the object really ends. An outline pixel acts
// only where its surface's orientation can be rebuilt from depth: on surfaces seen at moderate angles by the
// depth step to its neighbours, and on a plane seen edge-on, at any angle and distance, by the plane its
// neighbours continue (SSDMSilhouette::PlanarSide), so a corridor wall extends all along its length. The movement follows where the relief column really points on
// screen, blended towards the outline's normal as the surface turns to face the camera
// (SSDMSilhouette::ContourVector): on a wall seen at an angle or receding into the screen a stone moves as its
// real relief column does, keeping its slant and shape, while on surfaces seen head-on the visible face's
// relief stands in for the hidden side face across the outline.
//
// A stone walks its column from the outline to the tip and claims, with InterlockedMin at the column's depth
// so the nearest wins, every pixel it passes in front of that lies past the outline (spec 001 R3); pixels it
// passes behind or over its own surface are left and the walk goes on. At each step it claims a band across
// the column as wide as the spacing between neighbouring outline pixels (1 px on axis-aligned outlines, √2 on
// diagonals), so neighbouring columns tile the extended area without holes on any slope. The column starts at the surface the
// parallax drew at the outline, the polygon point moved by Masks2.y along the pixel's ray, so it continues the
// drawn stone without a step in depth; outline and background tests keep the polygon depth, which is what the
// neighbours in the depth buffer hold. A stone is not extended when the background just past it is a
// parallel surface right behind it (overlapping tiles, shingles, planks), whose tip would otherwise grow
// longer and repeat on the row below. An extension shorter than a pixel is drawn solid or not at all near
// the camera (solid when it covers at least half its pixel), so nothing blinks there; beyond 1500-2000 units
// it claims its first pixel with probability equal to its length, varied every frame, so temporal AA resolves
// it to that fraction of the pixel and far relief fades in continuously
// (SSDMSilhouette::SubPixelClaimProbability).
//
// Cuts claim the object's own pixels inwards along the outline's normal, from the outline pixel itself, by the
// contour's part across it, as far from the boundary as a stone's extension reaches outwards. Each points at
// the background pixel mirrored across the outline (the outline pixel at the first background pixel past it,
// each next pixel one farther), which is what lies behind the object there; cut claims carry a flag that
// sorts them after every extension, so a nearer object's extension over the same pixel wins. A cut is skipped
// when the object ends, or something nearer covers it, within the cut's length (a pole or a trim is never
// split), and stops where the mirrored pixel is not background. It is also skipped when the background past
// the joint is the joint's own surface farther on (SSDMSilhouette::ContinuesPlane): joints cut a wall seen
// along its length at its far edge, where it meets what lies beyond, but never across its face.

#include "Common/Random.hlsli"
#include "ScreenSpaceDisplacementMapping/silhouetteCommon.hlsli"

Texture2D<float> SceneDepth : register(t0);
Texture2D<float4> Masks2Texture : register(t1);  // .y = drawn surface's view-depth offset from the polygon, .z = signed relief contour height, both in game units

RWTexture2D<uint> SilhouetteClaims : register(u0);

/// Whether a pixel lies past the outline of a surface at `outlineDepth`: background, not a nearer object or the surface itself
bool IsBackground(int2 pixel, float outlineDepth, float outlineGap)
{
	return SSDMSilhouette::IsBackgroundDepth(SSDMSilhouette::ViewDepth(SceneDepth, pixel), outlineDepth, outlineGap);
}

[numthreads(8, 8, 1)] void main(uint2 dispatchID : SV_DispatchThreadID) {
	const int2 source = int2(dispatchID);
	// The outline test and the normal need all neighbours, so skip the one-pixel frame of the render area
	if (any(source < 1) || any(float2(source) >= SSDMSilhouette::RenderSize() - 1.0))
		return;

	const float rawDepth = SceneDepth[source];
	if (rawDepth >= 1.0)
		return;  // sky

	const float4 masks2 = Masks2Texture[source];
	float contour = masks2.z * SilhouetteScale;
	if (contour == 0.0)
		return;

	const float3 basePoint = SSDMSilhouette::ViewPosition(float2(source), rawDepth);
	if (basePoint.z > MaxDistance)
		return;
	contour *= saturate((MaxDistance - basePoint.z) / max(FadeRange, 1.0));
	if (contour == 0.0)
		return;

	// Most relief pixels lie inside their surface: leave before the normal or any other neighbour work
	const float footprint = SSDMSilhouette::PixelFootprint(SceneDepth, source, basePoint);
	// Stones take any depth jump past the Outline Depth Gap, including the farther stretch of a wall seen along
	// its length; joints keep the grazing-surface tolerance so they only cut where the object really ends
	float outlineGap = contour > 0.0 ? SSDMSilhouette::StoneOutlineGap(contour) : SSDMSilhouette::OutlineGap(contour, footprint);
	float2 outward;
	if (!SSDMSilhouette::OutlineDirection(SceneDepth, source, basePoint.z, outlineGap, outward))
		return;

	// One height per stone along the outline: the smoothed height (same sign) drives every later step
	contour = SSDMSilhouette::SmoothedContour(SceneDepth, Masks2Texture, source, contour, basePoint.z, footprint, outward, outlineGap);
	outlineGap = contour > 0.0 ? SSDMSilhouette::StoneOutlineGap(contour) : SSDMSilhouette::OutlineGap(contour, footprint);

	float3 normal;
	if (!SSDMSilhouette::ReconstructNormal(SceneDepth, source, basePoint, normal))
		return;
	const float delta = SSDMSilhouette::ContourPixels(contour, footprint);
	const float3 contourVector = SSDMSilhouette::ContourVector(source, basePoint, normal, contour, delta, outward);

	// What lies just past the outline: the first background pixel, one or two out along the outline's normal
	const int2 first = SSDMSilhouette::PixelAlong(source, outward, 1.0);
	const int2 second = SSDMSilhouette::PixelAlong(source, outward, 2.0);
	const int2 behind = IsBackground(first, basePoint.z, outlineGap) ? first : second;

	uint previous;
	if (delta > 0.0) {
		// Stone: extend outwards along where its relief points on screen, unless a parallel sheet lies right
		// behind the outline
		if (!SSDMSilhouette::InRenderArea(behind) || SSDMSilhouette::IsStackedSheet(SceneDepth, behind, basePoint, normal, contour))
			return;

		const float reach = length(contourVector.xy);
		const float2 direction = reach > 1e-4 ? contourVector.xy / reach : outward;
		const float startDepth = SSDMSilhouette::DrawnDepth(basePoint.z, masks2.y);
		const float tipDepth = SSDMSilhouette::DrawnDepth(contourVector.z, masks2.y);
		float steps = round(reach);
		if (reach < 1.0) {
			// Shorter than a pixel: solid or absent near the camera, partial coverage far away
			// (SSDMSilhouette::SubPixelClaimProbability)
			if (Random::InterleavedGradientNoise(float2(source), SharedData::FrameCount) >= SSDMSilhouette::SubPixelClaimProbability(reach, basePoint.z))
				return;
			steps = 1.0;
		}
		steps = min(steps, (float)min(MaxSilhouettePixels, 127u));

		// Walk the column from the outline to its tip, claiming at each step a band across it as wide as the
		// spacing between neighbouring outline pixels: claim what it passes in front of past the outline; pixels
		// it passes behind (a nearer object) or over its own surface are left, and the walk goes on
		const float2 tangent = float2(-outward.y, outward.x);
		const float2 bandOffset = tangent * SSDMSilhouette::BandHalfWidth(tangent);
		int2 lastA = source;
		int2 lastB = source;
		[loop] for (float k = 1.0; k <= steps; k += 1.0)
		{
			const int2 targetA = SSDMSilhouette::BandPixel(source, direction, k, -bandOffset);
			const int2 targetB = SSDMSilhouette::BandPixel(source, direction, k, bandOffset);
			const bool insideA = SSDMSilhouette::InRenderArea(targetA);
			const bool insideB = SSDMSilhouette::InRenderArea(targetB);
			if (!insideA && !insideB)
				break;
			const float columnDepth = SSDMSilhouette::ColumnDepth(k, reach, startDepth, tipDepth);
			if (insideA && any(targetA != lastA) &&
				SSDMSilhouette::ColumnCovers(SSDMSilhouette::ViewDepth(SceneDepth, targetA), columnDepth, basePoint.z, outlineGap))
				InterlockedMin(SilhouetteClaims[targetA], SSDMSilhouette::PackClaim(columnDepth, source - targetA), previous);
			if (insideB && any(targetB != targetA) && any(targetB != lastB) &&
				SSDMSilhouette::ColumnCovers(SSDMSilhouette::ViewDepth(SceneDepth, targetB), columnDepth, basePoint.z, outlineGap))
				InterlockedMin(SilhouetteClaims[targetB], SSDMSilhouette::PackClaim(columnDepth, source - targetB), previous);
			lastA = targetA;
			lastB = targetB;
		}
	} else {
		// Joint: cut inwards from the outline pixel itself by the contour vector's part across the outline,
		// showing the background mirrored across it. A sub-pixel cut has no stable source and is skipped.
		const float cutPixels = -dot(contourVector.xy, outward);
		if (cutPixels < 1.0)
			return;
		// A joint whose background is its own surface farther on (a wall seen along its length) is on the wall's
		// face, not at its end, and never cuts
		if (!SSDMSilhouette::InRenderArea(behind) ||
			SSDMSilhouette::ContinuesPlane(SSDMSilhouette::ViewPosition(float2(behind), SceneDepth[behind]), basePoint, normal))
			return;
		const uint length = (uint)min(round(cutPixels), (float)min(MaxSilhouettePixels, 63u));
		if (SSDMSilhouette::CutIsThin(SceneDepth, source, outward, length, basePoint.z, outlineGap, basePoint, normal))
			return;

		// The outline pixel shows `behind`, and each next pixel inwards the background one pixel farther past it,
		// so the cut covers `length` pixels from the boundary between object and background, as a stone's
		// extension does outwards. `last` starts outside the render area, where no target lies (CutIsThin skips a
		// cut that would leave it), so the outline pixel is not skipped as a repeat.
		const float mirrorStart = all(behind == first) ? 1.0 : 2.0;
		int2 last = int2(-1, -1);
		[loop] for (uint k = 0; k < length; ++k)
		{
			const int2 target = SSDMSilhouette::PixelAlong(source, -outward, float(k));
			const int2 mirror = SSDMSilhouette::PixelAlong(source, outward, float(k) + mirrorStart);
			if (all(target == last))
				continue;
			last = target;
			if (!SSDMSilhouette::InRenderArea(mirror) || !IsBackground(mirror, basePoint.z, outlineGap))
				break;
			InterlockedMin(SilhouetteClaims[target], SSDMSilhouette::PackCutClaim(basePoint.z, mirror - target), previous);
		}
	}
}
