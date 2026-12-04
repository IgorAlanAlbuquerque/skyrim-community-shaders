// Screen Space Displacement Mapping silhouettes, pass 3 of 3: depth of the extended area.
//
// The resolve gives extended pixels the object's colour, but the depth buffer still holds the background behind
// them. Passes after the silhouettes read that depth: temporal AA picks each pixel's motion from the nearest
// depth around it, volumetric lighting marches to it, water fades and refracts against it, and particles and
// other transparents depth-test against it. Each of them would treat the extension as the background and mix it
// back in. This full-screen pass writes, wherever the resolve wrote, the depth of what it showed:
//
// - an extension: its column's view depth from the claim word, through the frame's projection
//   (SSDMSilhouette::DeviceDepth);
// - a cut whose mirrored background pixel is not itself claimed: that pixel's depth, read from the depth copy
//   taken before this pass, the same pixel whose colour the resolve copied;
// - anything else: discarded, so the depth there is left as it is. Stencil is never written.
//
// It runs after the debug view, which reads the same depth copy and must see the depth the scatter saw. The
// conditions below mirror silhouetteResolve.cs.hlsl exactly, so depth is written only where colour was.

struct VS_OUTPUT
{
	float4 Position: SV_POSITION;
};

#if defined(VSHADER)

/// Full-screen triangle from the vertex index, with no vertex buffer
VS_OUTPUT main(uint vertexId : SV_VertexID)
{
	VS_OUTPUT output;
	output.Position = float4(float(vertexId / 2) * 4.0 - 1.0, float(vertexId % 2) * 4.0 - 1.0, 0.0, 1.0);
	return output;
}

#endif

#if defined(PSHADER)

#	include "ScreenSpaceDisplacementMapping/silhouetteCommon.hlsli"

Texture2D<uint> SilhouetteClaims : register(t0);
Texture2D<float> SceneDepth : register(t1);  // the depth copy taken before this pass, as the scatter saw it

// SilhouetteCB (b0, from silhouetteCommon.hlsli), SharedData (b5) and PerFrame (b12), as in the compute passes

float main(VS_OUTPUT input) : SV_Depth
{
	const int2 target = int2(input.Position.xy);
	if (!SSDMSilhouette::InRenderArea(target))
		discard;

	const uint claim = SilhouetteClaims[target];
	if (claim == SSDMSilhouette::kEmptyClaim)
		discard;

	const int2 source = target + SSDMSilhouette::UnpackSourceOffset(claim);
	if (!SSDMSilhouette::InRenderArea(source))
		discard;

	if (SSDMSilhouette::IsCutClaim(claim)) {
		// The resolve leaves a cut as is where its background pixel is covered by an extension
		if (SilhouetteClaims[source] != SSDMSilhouette::kEmptyClaim)
			discard;
		return SceneDepth[source];
	}

	return SSDMSilhouette::DeviceDepth(float2(target), SSDMSilhouette::ClaimDepth(claim));
}

#endif
