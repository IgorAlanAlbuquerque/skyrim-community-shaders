// Screen Space Displacement Mapping debug view.
// Mode 0, depth offset (Masks2.y): red = the shown surface is closer than its polygon (raised relief),
//   blue = farther (recessed), black = no offset.
// Mode 1, silhouette protrusion (Masks2.z): green, brightness = protrusion / VisualRange.
// Mode 2, silhouette coverage: pixels claimed by the scatter pass, cyan where they show the mirrored
//   surface texture, magenta where they fall back to the column's edge pixel (the same
//   SSDMSilhouette::ColourSource rule the resolve applies), brighter the farther the relief reached;
//   protrusion shown dimly underneath for context.
// Mode 3, profile weight (SSDMSilhouette::ProfileWeight, the scatter's rule): white where relief may extend
//   an outline fully, fading to black where the surface faces the camera; dimmed where there is no relief.
// Mode 4, region relief (Masks2.z while ReliefDebug is set): yellow brightness = relief / VisualRange, in
//   game units; green where it reaches ReliefThreshold, so the pack-independent decision can be read.

#include "ScreenSpaceDisplacementMapping/silhouetteCommon.hlsli"

Texture2D<float4> Masks2Texture : register(t0);
Texture2D<uint> SilhouetteClaims : register(t1);  // bound only in mode 2
Texture2D<float> SceneDepth : register(t2);       // bound only in modes 2 and 3
RWTexture2D<unorm float4> DebugOutput : register(u0);

// SilhouetteCB (b0, from silhouetteCommon.hlsli), SharedData (b5) and PerFrame (b12) are bound only in modes 2 and 3
cbuffer DebugViewCB : register(b1)
{
	float VisualRange;  // game units mapped to full brightness
	uint Mode;
	float ReliefThreshold;  // mode 4: game units above which a region is marked green
	float pad0;             // MaxSilhouettePixels for mode 2 comes from SilhouetteCB
};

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
		color = float3(0.0, saturate(masks2.z / range), 0.0);
	} else if (Mode == 3) {
		const int2 pixel = int2(dispatchID);
		const float rawDepth = SceneDepth[pixel];
		float weight = 0.0;
		// The normal needs all four neighbours, so skip the render area's one-pixel frame, like the scatter
		[branch] if (all(pixel >= 1) && all(float2(pixel) < SSDMSilhouette::RenderSize() - 1.0) && rawDepth < 1.0)
		{
			const float3 position = SSDMSilhouette::ViewPosition(float2(pixel), rawDepth);
			float3 normal;
			if (SSDMSilhouette::ReconstructNormal(SceneDepth, pixel, position, normal))
				weight = SSDMSilhouette::ProfileWeight(normal, position);
		}
		color = weight * (masks2.z > 0.0 ? 1.0 : 0.25);
	} else if (Mode == 4) {
		const float relief = masks2.z;  // region relief in game units, written by GetParallaxProtrusion while ReliefDebug is set
		const float intensity = saturate(relief / range);
		color = (relief >= ReliefThreshold && relief > 0.0) ? float3(0.0, lerp(0.35, 1.0, intensity), 0.0) : float3(intensity, intensity, 0.0);
	} else {
		color = float3(0.0, 0.25 * saturate(masks2.z / range), 0.0);
		const uint claim = SilhouetteClaims[dispatchID];
		if (claim != SSDMSilhouette::kEmptyClaim) {
			const int2 target = int2(dispatchID);
			const int2 offset = SSDMSilhouette::UnpackSourceOffset(claim);
			const int2 source = target + offset;
			bool mirrored = false;
			[branch] if (SSDMSilhouette::InRenderArea(source))
				SSDMSilhouette::ColourSource(target, source, SilhouetteClaims, SceneDepth, Masks2Texture, mirrored);
			const float reach = saturate(length(float2(offset)) / max(float(MaxSilhouettePixels), 1.0));
			color = (mirrored ? float3(0.0, 1.0, 1.0) : float3(1.0, 0.0, 1.0)) * lerp(0.35, 1.0, reach);
		}
	}

	DebugOutput[dispatchID] = float4(color, 1.0);
}
