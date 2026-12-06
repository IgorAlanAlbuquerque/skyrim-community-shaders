// Screen Space Displacement Mapping debug view.
// Mode 0, depth offset (Masks2.y): red = the shown surface is closer than its polygon (raised relief),
//   blue = farther (recessed), black = no offset.
// Mode 1, relief contour height (Masks2.z): green above the local mean (stones, C > 0), red below it (joints
//   and a stone's lower edge, C < 0), brightness = |C| / VisualRange.
// Mode 2, silhouette coverage: pixels claimed by the scatter pass, coloured by where the extension takes its
//   colour (the same SSDMSilhouette::ColourSource rule the gather applies): cyan the mirrored surface texture,
//   blue the texture reflected back inside the part of the surface that stays on its plane (the mirror was off
//   the plane or outside the render area), white the edge pixel because the Edge texture source is selected,
//   magenta the edge pixel because the mirror is off the surface's plane with no on-plane span to reflect in,
//   violet the edge pixel because the mirror lies outside the render area with no on-plane span; orange where a
//   joint cuts in (dimmed when its background pixel is covered by an extension, so the gather leaves it as is),
//   brighter the farther the relief reached; contour height shown dimly underneath for context. Extensions over
//   their stone's own surface farther on, which only Extend Relief on Grazing Surfaces (GrazingRelief) draws, are
//   striped with dark diagonal bands over their colour. Red marks holes:
//   unclaimed pixels between two extension claims on opposite sides (left-right, up-down or diagonal) that are in
//   front of what the pixel shows, so the background shows through the extended area there. Yellow marks pixels
//   whose claimed or unclaimed state changed since the last frame (blinking or partial coverage); with temporal
//   AA it is expected only along an extension's outer edge, which moves with the jitter.
// Mode 3, contour (the scatter's decision, with its helpers: the height smoothed along the outline, the 5x5
//   direction, a stone's background past its relief off its own plane, or with GrazingRelief also on its own
//   plane farther on past OwnPlaneStep with its height capped by that depth step, the stone's column starting at
//   the drawn surface as far as the relief moves it along the line of sight, Masks2.y): on outline pixels, green where a stone extends, red where
//   a joint cuts in, brightness = pixels moved / (VisualRange * 8), the green dimmed by the claim probability of a
//   far sub-pixel stone. Where the scatter claims nothing, one colour per reason, in the order it tests them:
//   a stone skipped as a stacked sheet (or whose background lies outside the render area) yellow, shorter than
//   half a pixel near the camera light grey, whose column covers nothing past the outline teal; a cut under one
//   pixel dark grey, with no background to mirror (outside the render area) violet, on a wall seen along its
//   length (its background is the same surface farther on) white, through a thin structure orange, whose first
//   pixel past the outline is not background magenta. Blue where the outline's orientation cannot be trusted
//   (thin, strongly curved, or cut off on both sides), so the scatter leaves it; other relief pixels dim green
//   or red.
// Mode 4, signed region relief, dilated to its diagonal neighbours (Masks2.z while ReliefDebug is set),
//   brightness = |relief| / VisualRange, in game units: yellow for raised regions and blue for sunken ones
//   below ReliefThreshold; green for raised regions (stones) and red for sunken ones (joints) that pass it,
//   so the pack-independent decision can be read.
// Mode 5, SSGI relief: the depth offset as Screen Space GI applies it at its working resolution, coloured as mode 0:
//   clamp(Masks2.y * Depth Scale, +-Max Depth Offset) at the render pixel nearest the centre of the 2^m x 2^m block
//   one SSGI pixel shades (m = 0 full, 1 half, 2 quarter resolution), repeated over the block; black while
//   "Apply to Screen Space GI" is inactive.

#include "ScreenSpaceDisplacementMapping/silhouetteCommon.hlsli"

Texture2D<float4> Masks2Texture : register(t0);
Texture2D<uint> SilhouetteClaims : register(t1);  // bound only in mode 2
Texture2D<float> SceneDepth : register(t2);       // bound only in modes 2 and 3
Texture2D<uint> PreviousClaims : register(t3);    // bound only in mode 2: last frame's claims, valid when PreviousClaimsValid
RWTexture2D<unorm float4> DebugOutput : register(u0);

// SilhouetteCB (b0, from silhouetteCommon.hlsli), SharedData (b5) and PerFrame (b12) are bound only in modes 2 and 3
cbuffer DebugViewCB : register(b1)
{
	float VisualRange;  // game units mapped to full brightness
	uint Mode;
	float ReliefThreshold;     // mode 4: game units above which a region is marked green
	uint PreviousClaimsValid;  // mode 2: PreviousClaims holds last frame's claims (MaxSilhouettePixels comes from SilhouetteCB)
	uint SSGIBlockShift;       // mode 5: Screen Space GI's resolution mip (0 full, 1 half, 2 quarter)
	float SSGIDepthScale;      // mode 5: the Depth Scale SSGI applies, 0 while the option is inactive
	float SSGIMaxDepthOffset;  // mode 5: the clamp SSGI applies, in game units
	float pad0;
};

/// Mode 3: whether a pixel lies past the outline of a surface at `outlineDepth` (silhouetteScatter.cs.hlsl's IsBackground)
bool IsBackground(int2 pixel, float outlineDepth, float outlineGap)
{
	return SSDMSilhouette::IsBackgroundDepth(SSDMSilhouette::ViewDepth(SceneDepth, pixel), outlineDepth, outlineGap);
}

/// Mode 2: whether `pixel` is claimed by an extension nearer than view depth `depth`
bool IsExtensionClaim(int2 pixel, float depth)
{
	if (!SSDMSilhouette::InRenderArea(pixel))
		return false;
	const uint claim = SilhouetteClaims[pixel];
	return claim != SSDMSilhouette::kEmptyClaim && !SSDMSilhouette::IsCutClaim(claim) && depth > SSDMSilhouette::ClaimDepth(claim);
}

/**
 * Mode 2: whether an unclaimed pixel is a hole inside the extended area: both pixels of an opposite pair of
 * neighbours (left-right, up-down or a diagonal) are extension claims in front of what this pixel shows, so
 * the background shows through between them.
 */
bool IsHole(int2 pixel)
{
	if (!SSDMSilhouette::InRenderArea(pixel))
		return false;
	const float depth = SSDMSilhouette::ViewDepth(SceneDepth, pixel);
	const int2 pairs[4] = { int2(1, 0), int2(0, 1), int2(1, 1), int2(1, -1) };
	[unroll] for (int i = 0; i < 4; ++i)
	{
		if (IsExtensionClaim(pixel + pairs[i], depth) && IsExtensionClaim(pixel - pairs[i], depth))
			return true;
	}
	return false;
}

/// Mode 3: the scatter's decision at a pixel (silhouetteScatter.cs.hlsl), with its claim probability instead of its per-frame noise
float3 ContourColor(int2 pixel, float storedContour, float depthOffset)
{
	// Why the scatter claims nothing, one colour per reason (file header, mode 3)
	const float3 kStackedSheet = float3(1.0, 1.0, 0.0);
	const float3 kSubPixelStone = 0.65;
	const float3 kEmptyColumn = float3(0.0, 0.6, 0.6);
	const float3 kSubPixelCut = 0.3;
	const float3 kNoBackground = float3(0.55, 0.0, 1.0);
	const float3 kAlongWall = float3(1.0, 1.0, 1.0);
	const float3 kThinStructure = float3(1.0, 0.5, 0.0);
	const float3 kNotBackground = float3(1.0, 0.0, 1.0);
	float contour = storedContour * SilhouetteScale;
	const float3 dim = contour < 0.0 ? float3(0.15, 0.0, 0.0) : (contour > 0.0 ? float3(0.0, 0.15, 0.0) : 0.0);
	const float rawDepth = SceneDepth[pixel];
	if (contour == 0.0 || rawDepth >= 1.0 || any(pixel < 1) || any(float2(pixel) >= SSDMSilhouette::RenderSize() - 1.0))
		return dim;

	const float3 basePoint = SSDMSilhouette::ViewPosition(float2(pixel), rawDepth);
	if (basePoint.z > MaxDistance)
		return dim;
	contour *= saturate((MaxDistance - basePoint.z) / max(FadeRange, 1.0));
	if (contour == 0.0)
		return dim;

	const float3 untrusted = float3(0.0, 0.45, 1.0);
	const float footprint = SSDMSilhouette::PixelFootprint(SceneDepth, pixel, basePoint);
	const float planeStep = SSDMSilhouette::OwnPlaneStep(footprint);
	// Initialised for the compiler: every path that reads them sets them first
	float outlineGap = 0.0;
	float2 outward = 0.0;
	float3 normal = float3(0.0, 0.0, -1.0);
	if (contour > 0.0) {
		// Stone: background past its relief off its own plane (with GrazingRelief, also its own plane farther on),
		// which needs the normal first
		if (!SSDMSilhouette::HasFartherNeighbour(SceneDepth, pixel, basePoint.z, planeStep))
			return dim;
		outlineGap = SSDMSilhouette::StoneOutlineGap(contour);
		// Without a normal the plane test cannot run: an outline by depth alone is one the scatter leaves
		if (!SSDMSilhouette::ReconstructNormal(SceneDepth, pixel, basePoint, normal))
			return SSDMSilhouette::OutlineDirection(SceneDepth, pixel, basePoint.z, outlineGap, outward) ? untrusted : dim;
		float largestStep;
		if (!SSDMSilhouette::StoneOutlineDirection(SceneDepth, pixel, basePoint, normal, outlineGap, planeStep, outward, largestStep))
			return dim;
		contour = SSDMSilhouette::SmoothedContour(SceneDepth, Masks2Texture, pixel, contour, basePoint.z, footprint, outward, normal, outlineGap);
		contour = min(contour, largestStep / max(EdgeThresholdScale, 1e-3));
		outlineGap = SSDMSilhouette::StoneOutlineGap(contour);
	} else {
		// Joint: keeps the grazing-surface tolerance so it only cuts where the object really ends
		outlineGap = SSDMSilhouette::OutlineGap(contour, footprint);
		if (!SSDMSilhouette::OutlineDirection(SceneDepth, pixel, basePoint.z, outlineGap, outward))
			return dim;
		// An outline the scatter leaves because its surface's orientation cannot be rebuilt from depth
		if (!SSDMSilhouette::ReconstructNormal(SceneDepth, pixel, basePoint, normal))
			return untrusted;
		contour = SSDMSilhouette::SmoothedContour(SceneDepth, Masks2Texture, pixel, contour, basePoint.z, footprint, outward, normal, outlineGap);
		outlineGap = SSDMSilhouette::OutlineGap(contour, footprint);
	}
	const float delta = SSDMSilhouette::ContourPixels(contour, footprint);
	const float3 contourVector = SSDMSilhouette::ContourVector(pixel, basePoint, normal, contour, delta, outward);
	const float range = max(VisualRange * 8.0, 1e-3);
	// The first background pixel across the outline (one or two out), as the scatter takes it
	const int2 first = SSDMSilhouette::PixelAlong(pixel, outward, 1.0);
	const int2 second = SSDMSilhouette::PixelAlong(pixel, outward, 2.0);
	const bool firstIsBackground = delta > 0.0 ?
	                                   SSDMSilhouette::IsStoneBackground(SSDMSilhouette::ViewPosition(float2(first), SceneDepth[first]), basePoint, normal, outlineGap, planeStep) :
	                                   IsBackground(first, basePoint.z, outlineGap);
	const int2 behind = firstIsBackground ? first : second;

	if (delta > 0.0) {
		// Stacked-sheet test on the pixel behind the outline, then the walk
		if (!SSDMSilhouette::InRenderArea(behind) || SSDMSilhouette::IsStackedSheet(SceneDepth, behind, basePoint, normal, contour))
			return kStackedSheet;
		const float reach = length(contourVector.xy);
		// A sub-pixel stone near the camera that the scatter never claims; far away it claims in some frames
		const float claimProbability = reach < 1.0 ? SSDMSilhouette::SubPixelClaimProbability(reach, basePoint.z) : 1.0;
		if (claimProbability <= 0.0)
			return kSubPixelStone;
		const float2 direction = reach > 1e-4 ? contourVector.xy / reach : outward;
		const float steps = min(max(round(reach), 1.0), (float)min(MaxSilhouettePixels, 127u));
		const float drawnOffset = SSDMSilhouette::ColumnDepthOffset(depthOffset, basePoint, normal, contour);
		if (!SSDMSilhouette::ColumnClaimsAny(SceneDepth, pixel, direction, float2(-outward.y, outward.x), steps, reach, basePoint, normal,
				SSDMSilhouette::DrawnDepth(basePoint.z, drawnOffset), SSDMSilhouette::DrawnDepth(contourVector.z, drawnOffset), outlineGap, planeStep))
			return kEmptyColumn;
		return float3(0.0, lerp(0.35, 1.0, saturate(reach / range)) * claimProbability, 0.0);
	}

	// The cut claims nothing when it is sub-pixel, lies on a wall's face (the pixel behind it is the same surface
	// farther on), would split a thin structure, or its first mirrored pixel, the first background pixel past the
	// outline (`behind`, which the outline pixel itself shows), is not background
	const float cutPixels = -dot(contourVector.xy, outward);
	if (cutPixels < 1.0)
		return kSubPixelCut;
	if (!SSDMSilhouette::InRenderArea(behind))
		return kNoBackground;
	if (SSDMSilhouette::ContinuesPlane(SSDMSilhouette::ViewPosition(float2(behind), SceneDepth[behind]), basePoint, normal))
		return kAlongWall;
	const uint length = (uint)min(round(cutPixels), (float)min(MaxSilhouettePixels, 63u));
	if (SSDMSilhouette::CutIsThin(SceneDepth, pixel, outward, length, basePoint.z, outlineGap, basePoint, normal))
		return kThinStructure;
	if (!IsBackground(behind, basePoint.z, outlineGap))
		return kNotBackground;
	return float3(lerp(0.35, 1.0, saturate(cutPixels / range)), 0.0, 0.0);
}

[numthreads(8, 8, 1)] void main(uint2 dispatchID : SV_DispatchThreadID) {
	uint2 dims;
	DebugOutput.GetDimensions(dims.x, dims.y);
	if (any(dispatchID >= dims))
		return;

	const float4 masks2 = Masks2Texture[dispatchID];
	const float range = max(VisualRange, 1e-3);
	float3 color;

	if (Mode == 0) {
		const float intensity = saturate(abs(masks2.y) / range);
		color = masks2.y < 0.0 ? float3(intensity, 0.0, 0.0) : float3(0.0, 0.0, intensity);
	} else if (Mode == 1) {
		const float intensity = saturate(abs(masks2.z) / range);
		color = masks2.z < 0.0 ? float3(intensity, 0.0, 0.0) : float3(0.0, intensity, 0.0);
	} else if (Mode == 3) {
		color = ContourColor(int2(dispatchID), masks2.z, masks2.y);
	} else if (Mode == 4) {
		const float relief = masks2.z;  // signed region relief in game units, written by GetParallaxProtrusion while ReliefDebug is set
		const float intensity = saturate(abs(relief) / range);
		const bool passes = abs(relief) >= ReliefThreshold && relief != 0.0;
		if (!passes)
			color = relief > 0.0 ? float3(intensity, intensity, 0.0) : float3(0.0, 0.0, intensity);
		else
			color = relief > 0.0 ? float3(0.0, lerp(0.35, 1.0, intensity), 0.0) : float3(lerp(0.35, 1.0, intensity), 0.0, 0.0);
	} else if (Mode == 5) {
		// Mirrors ScreenSpaceGI/prefilterDepths.cs.hlsl (the scaled, clamped offset per render pixel) and
		// ScreenSpaceGI/gi.cs.hlsl's centre depth (mip 0 at the render pixel of the shaded pixel's block nearest
		// the block centre): the offset each SSGI pixel shades at, repeated over its block
		float offset = 0.0;
		[branch] if (SSGIDepthScale > 0.0)
		{
			const uint size = 1u << SSGIBlockShift;
			const uint2 centre = ((dispatchID >> SSGIBlockShift) << SSGIBlockShift) + (size >> 1);
			offset = clamp(Masks2Texture[centre].y * SSGIDepthScale, -SSGIMaxDepthOffset, SSGIMaxDepthOffset);
		}
		const float intensity = saturate(abs(offset) / range);
		color = offset < 0.0 ? float3(intensity, 0.0, 0.0) : float3(0.0, 0.0, intensity);
	} else {
		const float context = 0.25 * saturate(abs(masks2.z) / range);
		color = masks2.z < 0.0 ? float3(context, 0.0, 0.0) : float3(0.0, context, 0.0);
		const uint claim = SilhouetteClaims[dispatchID];
		if (claim != SSDMSilhouette::kEmptyClaim) {
			const int2 target = int2(dispatchID);
			const int2 offset = SSDMSilhouette::UnpackSourceOffset(claim);
			const int2 source = target + offset;
			const float reach = saturate(length(float2(offset)) / max(float(MaxSilhouettePixels), 1.0));
			if (SSDMSilhouette::IsCutClaim(claim)) {
				const bool shown = SSDMSilhouette::InRenderArea(source) && SilhouetteClaims[source] == SSDMSilhouette::kEmptyClaim;
				color = float3(1.0, 0.5, 0.0) * (shown ? lerp(0.5, 1.0, reach) : 0.35);
			} else {
				uint reason = SSDMSilhouette::kColourOutside;
				[branch] if (SSDMSilhouette::InRenderArea(source))
					SSDMSilhouette::ColourSource(target, source, SceneDepth, Masks2Texture, reason);
				float3 reasonColor = float3(1.0, 0.0, 1.0);  // kColourOffPlane
				if (reason == SSDMSilhouette::kColourMirrored)
					reasonColor = float3(0.0, 1.0, 1.0);
				else if (reason == SSDMSilhouette::kColourReflected)
					reasonColor = float3(0.0, 0.5, 1.0);
				else if (reason == SSDMSilhouette::kColourEdgeSetting)
					reasonColor = float3(1.0, 1.0, 1.0);
				else if (reason == SSDMSilhouette::kColourOutside)
					reasonColor = float3(0.55, 0.0, 1.0);
				color = reasonColor * lerp(0.35, 1.0, reach);
				// A target on its stone's own plane farther on was claimed only because GrazingRelief is set: without it
				// SSDMSilhouette::IsStoneBackground refuses that plane. The scene depth is still unmoved here, so the
				// normal is the one the scatter rebuilt. Dark diagonal bands keep the colour source readable.
				[branch] if (SSDMSilhouette::InRenderArea(source))
				{
					const float3 sourcePoint = SSDMSilhouette::ViewPosition(float2(source), SceneDepth[source]);
					float3 sourceNormal;
					if (SSDMSilhouette::ReconstructNormal(SceneDepth, source, sourcePoint, sourceNormal) &&
						SSDMSilhouette::ContinuesPlane(SSDMSilhouette::ViewPosition(float2(target), SceneDepth[target]), sourcePoint, sourceNormal) &&
						((((uint)target.x + (uint)target.y) >> 2) & 1) != 0)
						color *= 0.2;
				}
			}
		}
		const bool claimed = claim != SSDMSilhouette::kEmptyClaim;
		const bool changed = PreviousClaimsValid != 0 && claimed == (PreviousClaims[dispatchID] == SSDMSilhouette::kEmptyClaim);
		if (!claimed && IsHole(int2(dispatchID)))
			color = float3(1.0, 0.0, 0.0);
		else if (changed)
			color = float3(1.0, 1.0, 0.0);
	}

	DebugOutput[dispatchID] = float4(color, 1.0);
}
