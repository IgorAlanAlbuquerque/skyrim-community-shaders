// Screen Space Displacement Mapping silhouettes, pass 2 of 3: list the pixels to move.
//
// Runs before Screen Space GI, subsurface scattering and the deferred composite, on the G-buffer as the material
// pass left it. For every claimed pixel it appends one entry (SSDMSilhouette::MovedPixel) holding the values the
// pixel takes in every G-buffer target and the depth; pass 3 (silhouetteWrite.hlsl) writes them. The passes after
// it then light an extension at its own position, as part of the scene.
//
// A claim is either an extension past an outline or a joint's cut into the object (SSDMSilhouette::IsCutClaim):
//
// - a cut shows the background pixel it points at, mirrored across the outline: every target, the motion vector
//   and the depth come from that pixel, so the cut is lit and reprojects as the background behind the object.
//   It is left as is when that pixel is itself covered by an extension, whose values are not the background's;
// - an extension shows its outline pixel's relief. Every material target (Main, normal/roughness, albedo,
//   specular, reflectance, Masks, Masks2) comes from the pixel mirrored into the surface at the same distance from
//   the outline (SSDMSilhouette::ColourSource), so the extension continues the surface's own texture; where the
//   mirror leaves the surface's plane or the view, the texture is reflected back inside the part of the surface
//   that stays on its plane, and only when that part is under a pixel, or when the Edge texture source is
//   selected, does it take the outline pixel. The motion vector comes from the outline pixel, so TAA and upscalers reproject one
//   extension with its surface. The depth is the column's, from the claim word.
//
// Nothing is written to the G-buffer during this pass, so every read sees the unmoved values without copies: a
// mirror another extension covers still shows what the scene drew there. Masks2 .y and .z (relief depth offset
// and contour height) are not carried: a moved pixel is no longer on its polygon, so it has neither.
// The packing mirrors silhouetteWrite.hlsl through SSDMSilhouette::PackMovedPixel / UnpackMovedPixel.

#include "ScreenSpaceDisplacementMapping/silhouetteCommon.hlsli"

Texture2D<uint> SilhouetteClaims : register(t0);
Texture2D<float> SceneDepth : register(t1);  // the published opaque depth the scatter read
Texture2D<float4> MainTexture : register(t2);
Texture2D<float2> MotionVectorsTexture : register(t3);
Texture2D<float4> NormalRoughnessTexture : register(t4);
Texture2D<float4> AlbedoTexture : register(t5);
Texture2D<float3> SpecularTexture : register(t6);
Texture2D<float3> ReflectanceTexture : register(t7);
Texture2D<float3> MasksTexture : register(t8);
Texture2D<float4> Masks2Texture : register(t9);  // .z = signed relief contour height in game units

AppendStructuredBuffer<SSDMSilhouette::MovedPixel> MovedPixels : register(u0);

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

	int2 materialSource;
	float depth;
	if (SSDMSilhouette::IsCutClaim(claim)) {
		if (SilhouetteClaims[source] != SSDMSilhouette::kEmptyClaim)
			return;
		materialSource = source;
		depth = SceneDepth[source];
	} else {
		uint reason;
		materialSource = SSDMSilhouette::ColourSource(target, source, SceneDepth, Masks2Texture, reason);
		depth = SSDMSilhouette::DeviceDepth(float2(target), SSDMSilhouette::ClaimDepth(claim));
	}

	SSDMSilhouette::MovedPixelValues values;
	values.target = uint2(target);
	values.depth = depth;
	values.main = MainTexture[materialSource];
	values.motion = MotionVectorsTexture[source];
	values.normalRoughness = NormalRoughnessTexture[materialSource];
	values.albedo = AlbedoTexture[materialSource];
	values.specular = SpecularTexture[materialSource];
	values.reflectance = ReflectanceTexture[materialSource];
	values.masks = MasksTexture[materialSource];
	values.masks2 = Masks2Texture[materialSource];
	MovedPixels.Append(SSDMSilhouette::PackMovedPixel(values));
}
