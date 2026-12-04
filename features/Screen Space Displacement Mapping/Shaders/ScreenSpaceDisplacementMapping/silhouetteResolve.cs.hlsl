// Screen Space Displacement Mapping silhouettes, pass 2 of 3.
//
// This pass writes colour, motion vectors and the normal/TAA-mask texel, but no depth: pass 3
// (silhouetteDepth.ps.hlsl) writes the depth of the pixels resolved here.
//
// A claim is either an extension past an outline or a joint's cut into the object (SSDMSilhouette::IsCutClaim).
// A cut shows the background pixel it points at, mirrored across the outline: colour, motion vector and
// normal/TAA mask all come from it, so the cut reads and reprojects as the background behind the object. It is
// left as is when that pixel is itself covered by an extension, whose colour is not the background's.
//
// Every extended pixel shows its outline pixel's relief. The colour comes from the pixel mirrored into
// the surface at the same distance from the outline (SSDMSilhouette::ColourSource), so the extension
// continues the surface's own texture instead of repeating one edge pixel; it falls back to the outline's
// edge pixel where the mirror leaves the surface's plane or the view, or when the Edge texture source is
// selected. A mirror another extension covers still counts: its colour is read from the copy. The motion
// vector (so TAA and upscalers reproject the extension with the surface) and the normal/TAA-mask texel
// (whose mask channels are 0 for every opaque pixel; the normal keeps vanilla SSR consistent) always come
// from the edge pixel, keeping one extension consistent. Sources are read from copies taken before the
// scatter, so no pixel reads a value another thread is writing.

#include "ScreenSpaceDisplacementMapping/silhouetteCommon.hlsli"

Texture2D<uint> SilhouetteClaims : register(t0);
Texture2D<float4> MainCopy : register(t1);
Texture2D<float2> MotionVectorsCopy : register(t2);
Texture2D<float4> NormalTAAMaskSpecularMaskCopy : register(t3);
Texture2D<float> SceneDepth : register(t4);
Texture2D<float4> Masks2Texture : register(t5);  // .z = signed relief contour height in game units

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

	if (SSDMSilhouette::IsCutClaim(claim)) {
		if (SilhouetteClaims[source] != SSDMSilhouette::kEmptyClaim)
			return;
		MainRW[target] = MainCopy[source];
		MotionVectorsRW[target] = MotionVectorsCopy[source];
		NormalTAAMaskSpecularMaskRW[target] = NormalTAAMaskSpecularMaskCopy[source];
		return;
	}

	uint reason;
	const int2 colourSource = SSDMSilhouette::ColourSource(target, source, SceneDepth, Masks2Texture, reason);

	MainRW[target] = MainCopy[colourSource];
	MotionVectorsRW[target] = MotionVectorsCopy[source];
	NormalTAAMaskSpecularMaskRW[target] = NormalTAAMaskSpecularMaskCopy[source];
}
