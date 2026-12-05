// Screen Space Displacement Mapping silhouettes, pass 3 of 3: write the moved pixels.
//
// Draws one point per entry silhouetteGather.cs.hlsl appended (an indirect draw whose vertex count is the list's
// count) and writes the entry's values into the eight G-buffer targets and the depth. The render target order
// must match the RTV array ScreenSpaceDisplacementMapping::DrawSilhouettes binds:
// SV_Target0 Main, 1 motion vectors, 2 normal/roughness, 3 albedo, 4 specular, 5 reflectance, 6 Masks, 7 Masks2.
//
// Masks2 is written as (x, 0, 0, w): a moved pixel is no longer on its polygon, so it has no relief depth offset
// (.y, read by Screen Space GI's depth prefilter) and no contour height (.z, read by the scatter).
//
// The depth matters to the passes after the silhouettes: Screen Space GI and the composite rebuild positions from
// it, temporal AA picks each pixel's motion from the nearest depth around it, volumetric lighting marches to it,
// water fades and refracts against it, and particles and other transparents depth-test against it. Each of them
// would treat the extension as the background otherwise. The depth state is ALWAYS with writes on and stencil off,
// so every listed pixel takes its value whatever was there.

#include "ScreenSpaceDisplacementMapping/silhouetteCommon.hlsli"

struct VS_OUTPUT
{
	float4 Position: SV_POSITION;
	nointerpolation uint4 A: TEXCOORD0;
	nointerpolation uint4 B: TEXCOORD1;
	nointerpolation uint4 C: TEXCOORD2;
	nointerpolation uint2 D: TEXCOORD3;
};

#if defined(VSHADER)

StructuredBuffer<SSDMSilhouette::MovedPixel> MovedPixels : register(t0);

/// One point per entry, at its target pixel's centre over the whole depth texture (the write's viewport)
VS_OUTPUT main(uint vertexId : SV_VertexID)
{
	VS_OUTPUT output = (VS_OUTPUT)0;
	// The list's counter keeps counting past the buffer's end; those entries were never stored
	if (vertexId >= MovedPixelCapacity) {
		output.Position = float4(2.0, 2.0, 0.0, 1.0);  // outside clip space: culled
		return output;
	}

	const SSDMSilhouette::MovedPixel entry = MovedPixels[vertexId];
	const float2 target = float2(entry.a.x & 0xFFFF, entry.a.x >> 16);
	const float2 ndc = (target + 0.5) / WriteTargetSize * float2(2.0, -2.0) + float2(-1.0, 1.0);
	output.Position = float4(ndc, 0.0, 1.0);
	output.A = entry.a;
	output.B = entry.b;
	output.C = entry.c;
	output.D = entry.d;
	return output;
}

#endif

#if defined(PSHADER)

struct PS_OUTPUT
{
	float4 Main: SV_Target0;
	float2 MotionVectors: SV_Target1;
	float4 NormalRoughness: SV_Target2;
	float4 Albedo: SV_Target3;
	float4 Specular: SV_Target4;
	float4 Reflectance: SV_Target5;
	float4 Masks: SV_Target6;
	float4 Masks2: SV_Target7;
	float Depth: SV_Depth;
};

PS_OUTPUT main(VS_OUTPUT input)
{
	SSDMSilhouette::MovedPixel entry;
	entry.a = input.A;
	entry.b = input.B;
	entry.c = input.C;
	entry.d = input.D;
	const SSDMSilhouette::MovedPixelValues values = SSDMSilhouette::UnpackMovedPixel(entry);

	PS_OUTPUT output;
	output.Main = values.main;
	output.MotionVectors = values.motion;
	output.NormalRoughness = values.normalRoughness;
	output.Albedo = values.albedo;
	output.Specular = float4(values.specular, 0.0);
	output.Reflectance = float4(values.reflectance, 0.0);
	output.Masks = float4(values.masks, 0.0);
	output.Masks2 = values.masks2;
	output.Depth = values.depth;
	return output;
}

#endif
