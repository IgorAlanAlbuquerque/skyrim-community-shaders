// Screen Space Displacement Mapping silhouettes, pass 1 of 2.
//
// Every relief pixel owns a column from its polygon point P to the heightfield above it, P + N * H
// (N: geometric normal rebuilt from depth, H: protrusion from Masks2.z). The column is walked in screen
// space; each pixel it crosses that lies behind a depth discontinuity (background past an outline) is
// claimed with InterlockedMin, so the nearest column wins. Face-on surfaces project their columns to a
// point and claim nothing, which keeps POM's interior relief untouched. Relief shows on an outline only in
// profile: H is scaled down as the surface turns to face the camera (SSDMSilhouette::ProfileWeight), so
// thin structures seen face-on, such as roof tiles from above, do not grow longer.

#include "ScreenSpaceDisplacementMapping/silhouetteCommon.hlsli"

Texture2D<float> SceneDepth : register(t0);
Texture2D<float4> Masks2Texture : register(t1);  // .z = protrusion in game units

RWTexture2D<uint> SilhouetteClaims : register(u0);

float SceneViewDepth(int2 pixel)
{
	return SSDMSilhouette::ViewPosition(float2(pixel), SceneDepth[pixel]).z;
}

[numthreads(8, 8, 1)] void main(uint2 dispatchID : SV_DispatchThreadID) {
	const int2 source = int2(dispatchID);
	// The normal needs all four neighbours, so skip the one-pixel frame of the render area
	if (any(source < 1) || any(float2(source) >= SSDMSilhouette::RenderSize() - 1.0))
		return;

	const float rawDepth = SceneDepth[source];
	if (rawDepth >= 1.0)
		return;  // sky

	float protrusion = Masks2Texture[source].z * SilhouetteScale;
	if (protrusion <= 0.0)
		return;

	const float3 basePoint = SSDMSilhouette::ViewPosition(float2(source), rawDepth);
	if (basePoint.z > MaxDistance)
		return;
	protrusion *= saturate((MaxDistance - basePoint.z) / max(FadeRange, 1.0));
	if (protrusion <= 0.0)
		return;

	float3 normal;
	if (!SSDMSilhouette::ReconstructNormal(SceneDepth, source, basePoint, normal))
		return;
	// A relief profile is visible only where the line of sight grazes the surface
	protrusion *= SSDMSilhouette::ProfileWeight(normal, basePoint);
	if (protrusion <= 0.0)
		return;
	const float3 topPoint = basePoint + normal * protrusion;

	const float2 start = SSDMSilhouette::ProjectToPixel(basePoint);
	const float2 delta = SSDMSilhouette::ProjectToPixel(topPoint) - start;
	const float segmentLength = max(abs(delta.x), abs(delta.y));
	if (segmentLength < 1.0)
		return;  // face-on: the column covers only its own pixel

	const float segmentSteps = ceil(segmentLength);
	const uint steps = min((uint)segmentSteps, min(MaxSilhouettePixels, 127u));
	const float edgeThreshold = max(EdgeThresholdMin, EdgeThresholdScale * protrusion);

	[loop] for (uint i = 1; i <= steps; ++i)
	{
		const float t = float(i) / segmentSteps;
		const int2 target = int2(floor(start + delta * t + 0.5));
		if (all(target == source))
			continue;
		if (!SSDMSilhouette::InRenderArea(target))
			break;

		const float columnDepth = lerp(basePoint.z, topPoint.z, t);
		const float sceneDepth = SceneViewDepth(target);

		// In front of what is there, and what is there lies past an outline rather than on this surface
		if (sceneDepth > columnDepth + DepthBias && sceneDepth - basePoint.z > edgeThreshold) {
			uint previous;
			InterlockedMin(SilhouetteClaims[target], SSDMSilhouette::PackClaim(columnDepth, source - target), previous);
		}
	}
}
