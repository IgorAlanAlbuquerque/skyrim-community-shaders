#ifndef SSDM_SILHOUETTE_COMMON_HLSLI
#define SSDM_SILHOUETTE_COMMON_HLSLI

// Shared by silhouetteScatter.cs.hlsl, silhouetteResolve.cs.hlsl and debugView.cs.hlsl. Pixel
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
	uint TextureSource;    // kTextureSourceMirrored or kTextureSourceEdge
	float ProfileSinFull;  // sin(ProfileAngle / 2): full relief below this facing
	float ProfileSinZero;  // sin(ProfileAngle): no relief at or above this facing
	float2 pad1;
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

	/// Claim word: nearest column depth (fp16, ordered like uint) above, source offset (signed 8-bit x, y) below
	uint PackClaim(float columnDepth, int2 sourceOffset)
	{
		return (f32tof16(columnDepth) << 16) | ((uint(sourceOffset.x) & 0xFF) << 8) | (uint(sourceOffset.y) & 0xFF);
	}

	int2 UnpackSourceOffset(uint claim)
	{
		// Shift each signed byte to the top, then arithmetic-shift back down to sign-extend it
		return int2(int(claim << 16) >> 24, int(claim << 24) >> 24);
	}

	/**
	 * Geometric normal from depth: per axis, the neighbour on the same surface (smaller depth step) wins.
	 * Returns false when an axis has no neighbour on the surface (both cross a depth discontinuity), which
	 * happens on thin or strongly curved geometry; extruding there would follow a meaningless direction.
	 */
	bool ReconstructNormal(Texture2D<float> sceneDepth, int2 pixel, float3 center, out float3 normal)
	{
		const float3 right = ViewPosition(float2(pixel + int2(1, 0)), sceneDepth[pixel + int2(1, 0)]);
		const float3 left = ViewPosition(float2(pixel - int2(1, 0)), sceneDepth[pixel - int2(1, 0)]);
		const float3 down = ViewPosition(float2(pixel + int2(0, 1)), sceneDepth[pixel + int2(0, 1)]);
		const float3 up = ViewPosition(float2(pixel - int2(0, 1)), sceneDepth[pixel - int2(0, 1)]);

		const float stepRight = abs(right.z - center.z);
		const float stepLeft = abs(center.z - left.z);
		const float stepDown = abs(down.z - center.z);
		const float stepUp = abs(center.z - up.z);

		const float3 dx = stepRight < stepLeft ? right - center : center - left;
		const float3 dy = stepDown < stepUp ? down - center : center - up;

		const float3 crossed = cross(dy, dx);
		const float crossedLength = length(crossed);
		// Degenerate neighbourhood (equal positions): extrude towards the camera, which projects to a point
		normal = crossedLength > 1e-6 ? crossed / crossedLength : normalize(-center);
		normal = dot(normal, -center) < 0.0 ? -normal : normal;

		return min(stepRight, stepLeft) <= EdgeThresholdMin && min(stepDown, stepUp) <= EdgeThresholdMin;
	}

	/**
	 * How much of its relief a surface point may show on an outline (research R4 of spec 004).
	 *
	 * A relief profile is visible only where the line of sight grazes the surface (a wall seen along its
	 * length, the horizon of a rock). Where the surface faces the viewer and simply ends, as a thin roof
	 * tile seen from above, its outline is already drawn and extending it would only make it longer.
	 * Returns 1 while the sine of the angle between line of sight and surface is below ProfileSinFull,
	 * 0 from ProfileSinZero on, and a smooth blend in between.
	 */
	float ProfileWeight(float3 normal, float3 viewPosition)
	{
		const float facing = saturate(dot(normal, normalize(-viewPosition)));
		return 1.0 - smoothstep(ProfileSinFull, ProfileSinZero, facing);
	}

	/**
	 * Pixel whose colour an extended pixel shows (research R2/R3 of spec 003).
	 *
	 * Mirrored: the pixel at the same distance inside the outline as `target` lies outside it,
	 * s = source + (source - target), so the protrusion continues the surface's own texture at 1:1 density.
	 * It is used only when it is inside the render area, not claimed itself (the main copy there still holds
	 * background) and on the plane of `source`'s surface. The plane test, rather than a view-depth
	 * difference, keeps working on surfaces seen at grazing angles, where depth changes quickly along the
	 * surface. Otherwise, or when TextureSource is Edge, the column's own edge pixel `source` is returned.
	 * `source` always has a valid normal: the scatter only creates columns where ReconstructNormal succeeds,
	 * and never on the render area's one-pixel frame.
	 */
	int2 ColourSource(int2 target, int2 source, Texture2D<uint> claims, Texture2D<float> sceneDepth, Texture2D<float4> masks2, out bool mirrored)
	{
		mirrored = false;
		const int2 mirror = source + (source - target);
		// Nested branches: HLSL evaluates both sides of ||, and the load at `mirror` must follow the bounds check
		[branch] if (TextureSource == kTextureSourceMirrored && InRenderArea(mirror))
		{
			[branch] if (claims[mirror] == kEmptyClaim)
			{
				const float3 basePoint = ViewPosition(float2(source), sceneDepth[source]);
				const float3 mirrorPoint = ViewPosition(float2(mirror), sceneDepth[mirror]);
				float3 normal;
				ReconstructNormal(sceneDepth, source, basePoint, normal);
				const float threshold = max(EdgeThresholdMin, EdgeThresholdScale * masks2[source].z * SilhouetteScale);
				mirrored = abs(dot(mirrorPoint - basePoint, normal)) <= threshold;
			}
		}
		return mirrored ? mirror : source;
	}
}

#endif  // SSDM_SILHOUETTE_COMMON_HLSLI
