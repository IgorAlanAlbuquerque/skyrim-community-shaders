#ifndef SCREEN_SPACE_DISPLACEMENT_MAPPING_HLSLI
#define SCREEN_SPACE_DISPLACEMENT_MAPPING_HLSLI

#include "Common/FrameBuffer.hlsli"
#include "Common/SharedData.hlsli"

// Screen Space Displacement Mapping: turns Extended Materials' parallax (POM) result into the
// view-space depth of the surface point the pixel actually shows, so screen-space effects that
// read the G-buffer depth (SSGI / SSAO) see the relief instead of the flat polygon.
//
// Lighting.hlsl writes the offset to Masks2.y and the silhouette protrusion to Masks2.z (the target is
// R16G16_FLOAT while this feature is loaded, R16G16B16A16_FLOAT when silhouettes were on at startup);
// the cleared value 0 means "no displacement", so pixels that never write them stay on the mesh plane.

namespace ScreenSpaceDisplacementMapping
{
	// Sanity bound for the stored offset, in game units; consumers apply the user-facing limit
	static const float kMaxDepthOffset = 4096.0;

	/// World-space vectors per unit of texture UV at this pixel, from screen-space derivatives.
	struct UVJacobian
	{
		float3 dpdu;
		float3 dpdv;
		float worldUnitsPerUV;  // geometric mean of |dpdu| and |dpdv|: converts POM heights (UV units) to world units
		bool valid;             // false on degenerate UV layouts
	};

	/**
	 * Solves [dP/dx; dP/dy] = J * [dP/du; dP/dv] for the world-space vectors per unit of UV.
	 * Branch-free so the derivatives stay in uniform control flow; call it from uniform control flow.
	 */
	UVJacobian GetUVJacobian(float3 worldPosition, float2 uv)
	{
		const float2 duvdx = ddx(uv);
		const float2 duvdy = ddy(uv);
		const float3 dpdx = ddx(worldPosition);
		const float3 dpdy = ddy(worldPosition);

		const float det = duvdx.x * duvdy.y - duvdx.y * duvdy.x;
		UVJacobian j;
		j.valid = abs(det) > 1e-30;
		const float rcpDet = j.valid ? rcp(det) : 0.0;
		j.dpdu = (duvdy.y * dpdx - duvdx.y * dpdy) * rcpDet;
		j.dpdv = (duvdx.x * dpdy - duvdy.x * dpdx) * rcpDet;
		// POM marches heights in UV units against a unit tangent frame; the geometric mean of the two
		// UV axis lengths converts them to world units on anisotropic UV layouts.
		j.worldUnitsPerUV = sqrt(length(cross(j.dpdu, j.dpdv)));
		return j;
	}

	/**
	 * View-space depth offset of the parallax surface point shown at this pixel, in game units
	 * (positive = farther from the camera than the polygon, negative = closer).
	 *
	 * The point is rebuilt in world space from the texel POM selected: the flat-surface position of
	 * the shifted UV (through the screen-space UV->world Jacobian) plus the heightfield height along
	 * the surface normal. Using the actual UV shift keeps the depth consistent with what is shaded,
	 * including Extended Materials' offset limiting and far blend.
	 *
	 * Must be called from uniform control flow: it takes screen-space derivatives.
	 *
	 * @param worldPosition   Camera-relative world position of the polygon (Lighting input.WorldPosition).
	 * @param uvOriginal      Mesh UV before parallax.
	 * @param uvParallax      UV after parallax.
	 * @param signedHeightUV  Heightfield height above the mesh plane in UV units (GetParallaxCoords output).
	 * @param surfaceNormalWS Normalized geometric (vertex) normal the parallax was marched against.
	 */
	float GetParallaxDepthOffset(float3 worldPosition, float2 uvOriginal, float2 uvParallax, float signedHeightUV, float3 surfaceNormalWS)
	{
		const UVJacobian j = GetUVJacobian(worldPosition, uvOriginal);
		const float2 uvShift = uvParallax - uvOriginal;

		const float3 offsetWS = j.dpdu * uvShift.x + j.dpdv * uvShift.y + surfaceNormalWS * (signedHeightUV * j.worldUnitsPerUV);
		const float depthOffset = FrameBuffer::WorldToView(offsetWS, false).z;

		// Pixels POM left alone (or degenerate UV layouts) must stay exactly on the polygon. The clamp
		// also keeps the fp16 target finite: D3D min/max return the non-NaN operand.
		const bool hasDisplacement = any(uvShift != 0.0) || signedHeightUV != 0.0;
		return (hasDisplacement && j.valid) ? clamp(depthOffset, -kMaxDepthOffset, kMaxDepthOffset) : 0.0;
	}

	/**
	 * Signed relief contour height of the relief point drawn at this pixel, in game units: how far the outline
	 * moves where this point forms it. Positive above the local mean (stones extend), negative below it (joints,
	 * mortar and a stone's lower bevelled edge cut in), 0 where the region is not eligible.
	 *
	 * Eligibility and height are separate. A point may move the outline only if its region stands out from, or
	 * sinks below, the surrounding relief by more than ReliefThreshold, measured in game units as the parallax
	 * draws it: the region height (baseRelief.w, the height map averaged down to 512 texels at the default
	 * settings and dilated to the farthest of its diagonal neighbours, so a stone face, borders included, passes
	 * or fails as a whole) minus the local mean (a few mips coarser, per Relief Neighbourhood), times the
	 * material's UV-unit height scale and the texture's world scale. Both heights are read at mips fixed relative
	 * to the texture (GetParallaxCoords), not the screen, so the measure, and the Relief debug reading, are the
	 * same at every distance. The ramp past the threshold is a tenth of it wide, so a stone that qualifies keeps
	 * its full height instead of fading.
	 * Because the measure is the relief the player sees, the decision does not depend on how a pack encodes
	 * its height map (range, mid-level, contrast): a shallow bark map and a deep stone map that draw the same
	 * depth get the same answer. A height map that is uniform or sits high everywhere has no relief and
	 * protrudes nowhere.
	 * The contour height is the point's height above the local mean, whichever side of it the point's region is
	 * on, so a stone's border whose region averages below the mean keeps its height. On an outline a stone's
	 * extension plus the cut of the joint beside it spans the stone's height above that joint as drawn, while
	 * the object's mean outline stays on the mesh's line and points below their surroundings never pass it.
	 * Bricks on maps POM draws entirely sunk still extend, since they stand above the mean.
	 * Written to Masks2.z for the silhouette scatter pass, or, while the Relief debug channel is shown
	 * (ReliefDebug), the signed region relief itself so it can be read in game units.
	 * Must be called from uniform control flow: it takes screen-space derivatives.
	 *
	 * @param worldPosition Camera-relative world position of the polygon (Lighting input.WorldPosition).
	 * @param uvOriginal    Mesh UV before parallax.
	 * @param baseRelief    GetParallaxCoords output: (height at the drawn point, local mean, UV-unit scale, dilated region height).
	 */
	float GetParallaxProtrusion(float3 worldPosition, float2 uvOriginal, float4 baseRelief)
	{
		const UVJacobian j = GetUVJacobian(worldPosition, uvOriginal);

		const float height = baseRelief.x;
		const float reference = baseRelief.y;
		const float relief = (baseRelief.w - reference) * baseRelief.z * j.worldUnitsPerUV;
		if (SharedData::ssdmSettings.ReliefDebug != 0)
			return j.valid ? clamp(relief, -kMaxDepthOffset, kMaxDepthOffset) : 0.0;

		// A joint region sits below the local mean by about as much as the stones around it stand above it,
		// so eligibility reads the region's distance from the mean either way
		const float threshold = SharedData::ssdmSettings.ReliefThreshold;
		const float eligible = saturate((abs(relief) - threshold) / max(0.1 * threshold, 0.02));

		const float contour = (height - reference) * baseRelief.z * eligible * j.worldUnitsPerUV;
		return j.valid ? clamp(contour, -kMaxDepthOffset, kMaxDepthOffset) : 0.0;
	}
}

#endif  // SCREEN_SPACE_DISPLACEMENT_MAPPING_HLSLI
