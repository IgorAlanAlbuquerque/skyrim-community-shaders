// Screen Space Displacement Mapping silhouettes, pass 2 of 2.
//
// Every pixel claimed by the scatter pass shows its column. The colour comes from the pixel mirrored into
// the surface at the same distance from the outline (SSDMSilhouette::ColourSource), so the protrusion
// continues the surface's own texture instead of repeating one edge pixel; it falls back to the column's
// edge pixel where the mirror leaves the surface, or when the Edge texture source is selected. The motion
// vector (so TAA and upscalers reproject the protrusion with the surface) and the normal/TAA-mask texel
// (whose mask channels are 0 for every opaque pixel; the normal keeps vanilla SSR consistent) always come
// from the edge pixel, keeping one column consistent. Sources are read from copies taken before the
// scatter, so no pixel reads a value another thread is writing.

#include "ScreenSpaceDisplacementMapping/silhouetteCommon.hlsli"

Texture2D<uint> SilhouetteClaims : register(t0);
Texture2D<float4> MainCopy : register(t1);
Texture2D<float2> MotionVectorsCopy : register(t2);
Texture2D<float4> NormalTAAMaskSpecularMaskCopy : register(t3);
Texture2D<float> SceneDepth : register(t4);
Texture2D<float4> Masks2Texture : register(t5);  // .z = protrusion in game units

RWTexture2D<float4> MainRW : register(u0);
RWTexture2D<float2> MotionVectorsRW : register(u1);
RWTexture2D<float4> NormalTAAMaskSpecularMaskRW : register(u2);

[numthreads(8, 8, 1)] void main(uint2 dispatchID : SV_DispatchThreadID) {
	const int2 target = int2(dispatchID);
	if (!SSDMSilhouette::InRenderArea(target))
		return;

	const uint claim = SilhouetteClaims[target];
	if (claim == SSDMSilhouette::kEmptyClaim)
		return;

	const int2 source = target + SSDMSilhouette::UnpackSourceOffset(claim);
	if (!SSDMSilhouette::InRenderArea(source))
		return;

	bool mirrored;
	const int2 colourSource = SSDMSilhouette::ColourSource(target, source, SilhouetteClaims, SceneDepth, Masks2Texture, mirrored);

	MainRW[target] = MainCopy[colourSource];
	MotionVectorsRW[target] = MotionVectorsCopy[source];
	NormalTAAMaskSpecularMaskRW[target] = NormalTAAMaskSpecularMaskCopy[source];
}
