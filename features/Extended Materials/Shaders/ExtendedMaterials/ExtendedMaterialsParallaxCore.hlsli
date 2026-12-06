#ifndef EXTENDED_MATERIALS_PARALLAX_CORE_HLSLI
#define EXTENDED_MATERIALS_PARALLAX_CORE_HLSLI

// EM_PARALLAX_CUSTOM_HEIGHT swaps the height texture for EMParallaxCustomHeight in the non-landscape march and soft shadow.
#if defined(LANDSCAPE) && defined(EM_PARALLAX_CUSTOM_HEIGHT)
#	error EM_PARALLAX_CUSTOM_HEIGHT has no landscape path
#endif

// signedHeightUV: height of the visible heightfield point above (+) or below (-) the mesh plane, in
// texture UV units, faded out with the far blend exactly like the returned UV shift. 0 when no march ran.
// baseRelief: for Screen Space Displacement Mapping's silhouettes, the normalized height at the point the
// march hit, the returned coords (x), its local mean from a coarser mip (y), the UV-unit scale
// maxHeight * (1 - far blend) (z) and the height averaged over a small region around it (w), dilated on
// meshes to the farthest from the mean among it and 4 diagonal neighbours on the centre's side of the mean,
// which decides whether the point belongs to relief that stands out. Only filled while SSDM silhouettes are
// active; 0 otherwise.
// Without Screen Space Displacement Mapping the output keeps its narrower type, because the wider one
// changes the compiled code of every permutation even though nothing reads it there.
#if defined(SCREEN_SPACE_DISPLACEMENT_MAPPING)
#	define EM_BASE_RELIEF float4
#else
#	define EM_BASE_RELIEF float3
#endif
#if defined(LANDSCAPE)
float2 GetParallaxCoords(PS_INPUT input, float distance, float2 coords, float mipLevels[6], float maxTexDim, float3 viewDir, float3x3 tbn, float noise, DisplacementParams params[6],
	StochasticOffsets sharedOffset,
	out float2 surfaceHeight,
	out float signedHeightUV,
	out EM_BASE_RELIEF baseRelief,
	out float weights[6])
#else
float2 GetParallaxCoords(float distance, float2 coords, float mipLevel, float3 viewDir, float3x3 tbn, float noise, Texture2D<float4> tex, SamplerState texSampler, uint channel, DisplacementParams params, bool applyMeshTV, StochasticOffsets meshOffset, out float2 surfaceHeight, out float signedHeightUV, out EM_BASE_RELIEF baseRelief)
#endif
{
	surfaceHeight = float2(0.5, 0.0);
	signedHeightUV = 0.0;
	baseRelief = 0.0;
#if defined(LANDSCAPE)
	maxTexDim = maxTexDim;
#endif
	float3 viewDirTS = normalize(mul(tbn, viewDir));
#if defined(LANDSCAPE)
	viewDirTS.xy /= viewDirTS.z * 0.7 + 0.3 + params[0].FlattenAmount;
#else
	viewDirTS.xy /= viewDirTS.z * 0.7 + 0.3 + params.FlattenAmount;
#endif

#if defined(LANDSCAPE)
	float distSq = dot(distance, distance);
	float nearBlendToFar = smoothstep(1024.0 * 1024.0, 2048.0 * 2048.0, distSq);
	float blendFactor = SharedData::extendedMaterialSettings.EnableHeightBlending ? sqrt(saturate(1 - nearBlendToFar)) : 0;
	float4 w1 = lerp(input.LandBlendWeights1, smoothstep(0, 1, input.LandBlendWeights1), blendFactor);
	float2 w2 = lerp(input.LandBlendWeights2.xy, smoothstep(0, 1, input.LandBlendWeights2.xy), blendFactor);
#	if defined(TRUE_PBR)
	float scale = max(params[0].HeightScale * w1.x, max(params[1].HeightScale * w1.y, max(params[2].HeightScale * w1.z, max(params[3].HeightScale * w1.w, max(params[4].HeightScale * w2.x, params[5].HeightScale * w2.y)))));
	float scalercp = rcp(max(scale, 1e-4));
	float maxHeight = 0.1 * scale;
#	else
	float scale = 1;
	float maxHeight = 0.1 * scale;
#	endif
#else
	float nearBlendToFar = 0.0;
	float scale = params.HeightScale;
	float maxHeight = 0.1 * scale;
#endif
	float minHeight = maxHeight * 0.5;

	float2 resultCoords = coords;

#if defined(LANDSCAPE)
	if (nearBlendToFar < 1.0) {
#else
#	if defined(TRUE_PBR)
	if ((PBRFlags & PBR::Flags::InterlayerParallax) != 0 || nearBlendToFar < 1.0)
#	else
	if (nearBlendToFar < 1.0)
#	endif
	{
#endif
		const float maxSteps = 16;
		uint numSteps = uint((maxSteps * (1.0 - nearBlendToFar)) + 0.5);
		numSteps = clamp(numSteps, 4, max(4, uint(scale * maxSteps)));
#if !defined(EM_PARALLAX_CUSTOM_HEIGHT)
		// At grazing angles the ray crosses many texels per step and steps over thin joints, so the count follows
		// the march's travel in texels of the mip it reads: one step per kTexelsPerStep texels, never below the
		// count above (head-on views keep it) and at most kMaxAdaptiveSteps, twice the base count, which
		// in-game tests showed is enough for continuous joints. The custom-height path keeps the count above.
		const float kTexelsPerStep = 4.0;
		const uint kMaxAdaptiveSteps = 32;
#	if defined(LANDSCAPE)
		const float marchTexDim = maxTexDim;
		// The finest layer's mip: the one whose joints are thinnest in texels
		const float marchMip = min(min(min(mipLevels[0], mipLevels[1]), min(mipLevels[2], mipLevels[3])), min(mipLevels[4], mipLevels[5]));
#	else
		uint2 marchTexSize;
		tex.GetDimensions(marchTexSize.x, marchTexSize.y);
		const float marchTexDim = (float)max(marchTexSize.x, marchTexSize.y);
		const float marchMip = mipLevel;
#	endif
		const float travelTexels = length(viewDirTS.xy * maxHeight) * marchTexDim * exp2(-max(marchMip, 0.0));
		numSteps = clamp((uint)ceil(travelTexels / kTexelsPerStep * (1.0 - nearBlendToFar)), numSteps, kMaxAdaptiveSteps);
#endif
		numSteps = (numSteps + 2) & ~3;

		float stepSize = rcp(numSteps);

		float2 offsetPerStep = viewDirTS.xy * float2(maxHeight, maxHeight) * stepSize.xx;
		float2 prevOffset = viewDirTS.xy * float2(minHeight, minHeight) + coords.xy;

		float prevBound = 1.0;
		float prevHeight = 1.0;

		float2 pt1 = 0;
		float2 pt2 = 0;

		uint numStepsTemp = numSteps;
		bool contactRefinement = false;

		[loop] while (numSteps > 0)
		{
			float4 currentOffset[2];
			currentOffset[0] = prevOffset.xyxy - float4(1, 1, 2, 2) * offsetPerStep.xyxy;
			currentOffset[1] = prevOffset.xyxy - float4(3, 3, 4, 4) * offsetPerStep.xyxy;
			float4 currentBound = prevBound.xxxx - float4(1, 2, 3, 4) * stepSize;

			float4 currHeight;
#if defined(LANDSCAPE)
#	if defined(TRUE_PBR)
			currHeight = GetTerrainHeightQuadRayMarch(noise, input, currentOffset[0].xy, currentOffset[0].zw, currentOffset[1].xy, currentOffset[1].zw, mipLevels, params, blendFactor, w1, w2, sharedOffset, weights) * scalercp + 0.5;
#	else
			currHeight = GetTerrainHeightQuadRayMarch(noise, input, currentOffset[0].xy, currentOffset[0].zw, currentOffset[1].xy, currentOffset[1].zw, mipLevels, params, blendFactor, w1, w2, sharedOffset, weights) + 0.5;
#	endif
#else
#	if defined(EM_PARALLAX_CUSTOM_HEIGHT)
			// The includer defines EM_PARALLAX_CUSTOM_HEIGHT and float EMParallaxCustomHeight(float2 uv, float mip).
			currHeight.x = EMParallaxCustomHeight(currentOffset[0].xy, mipLevel);
			currHeight.y = EMParallaxCustomHeight(currentOffset[0].zw, mipLevel);
			currHeight.z = EMParallaxCustomHeight(currentOffset[1].xy, mipLevel);
			currHeight.w = EMParallaxCustomHeight(currentOffset[1].zw, mipLevel);
#	else
#		if defined(TERRAIN_VARIATION)
			[branch] if (applyMeshTV)
			{
				currHeight.x = StochasticHeightChannel(tex, texSampler, currentOffset[0].xy, mipLevel, channel, meshOffset);
				currHeight.y = StochasticHeightChannel(tex, texSampler, currentOffset[0].zw, mipLevel, channel, meshOffset);
				currHeight.z = StochasticHeightChannel(tex, texSampler, currentOffset[1].xy, mipLevel, channel, meshOffset);
				currHeight.w = StochasticHeightChannel(tex, texSampler, currentOffset[1].zw, mipLevel, channel, meshOffset);
			}
			else
#		endif
			{
				currHeight.x = tex.SampleLevel(texSampler, currentOffset[0].xy, mipLevel)[channel];
				currHeight.y = tex.SampleLevel(texSampler, currentOffset[0].zw, mipLevel)[channel];
				currHeight.z = tex.SampleLevel(texSampler, currentOffset[1].xy, mipLevel)[channel];
				currHeight.w = tex.SampleLevel(texSampler, currentOffset[1].zw, mipLevel)[channel];
			}
#	endif

			currHeight = AdjustDisplacementNormalized(currHeight, params);
#endif

			bool4 testResult = currHeight >= currentBound;
			[branch] if (any(testResult))
			{
				float2 outOffset = 0;
				[flatten] if (testResult.w)
				{
					outOffset = currentOffset[1].xy;
					pt1 = float2(currentBound.w, currHeight.w);
					pt2 = float2(currentBound.z, currHeight.z);
				}
				[flatten] if (testResult.z)
				{
					outOffset = currentOffset[0].zw;
					pt1 = float2(currentBound.z, currHeight.z);
					pt2 = float2(currentBound.y, currHeight.y);
				}
				[flatten] if (testResult.y)
				{
					outOffset = currentOffset[0].xy;
					pt1 = float2(currentBound.y, currHeight.y);
					pt2 = float2(currentBound.x, currHeight.x);
				}
				[flatten] if (testResult.x)
				{
					outOffset = prevOffset;
					pt1 = float2(currentBound.x, currHeight.x);
					pt2 = float2(prevBound, prevHeight);
				}
				if (contactRefinement) {
					break;
				} else {
					contactRefinement = true;
					prevOffset = outOffset;
					prevBound = pt2.x;
					prevHeight = pt2.y;
					numSteps = numStepsTemp;
					stepSize /= (float)numSteps;
					offsetPerStep /= (float)numSteps;
					continue;
				}
			}

			prevOffset = currentOffset[1].zw;
			prevBound = currentBound.w;
			prevHeight = currHeight.w;
			numSteps -= 4;
		}

		float delta2 = pt2.x - pt2.y;
		float delta1 = pt1.x - pt1.y;
		float denominator = delta2 - delta1;

		float parallaxAmount = 0.0;
		[flatten] if (denominator == 0.0)
		{
			parallaxAmount = 0.0;
		}
		else
		{
			parallaxAmount = (pt1.x * delta2 - pt2.x * delta1) / denominator;
		}

#if defined(TRUE_PBR)
		if ((PBRFlags & PBR::Flags::InterlayerParallax) != 0)
			nearBlendToFar = 0;
		else
#endif
			nearBlendToFar *= nearBlendToFar;
		// offset = maxHeight * (parallaxAmount - 0.5): the march starts half a maxHeight above the mesh plane
		float offset = (1.0 - parallaxAmount) * -maxHeight + minHeight;
		surfaceHeight = float2(saturate(parallaxAmount), contactRefinement ? (1.0 - nearBlendToFar) * smoothstep(0.0, 0.01, scale) : 0.0);
		signedHeightUV = offset * (1.0 - nearBlendToFar);
		resultCoords = lerp(viewDirTS.xy * offset + coords.xy, coords, nearBlendToFar);

#if defined(SCREEN_SPACE_DISPLACEMENT_MAPPING)
		// Height at the point the march hit (the relief this pixel shows, so an outline pixel's silhouette
		// continues the stone drawn there; under the far blend the returned coords fall back to the unshifted
		// ones), its region height (a stone face's average) and its local mean (the same height a few mips
		// coarser), normalized like the march's taps. Silhouettes measure relief against that mean, so a height
		// map that sits high everywhere (bark, plaster) does not read as raised; the region height makes that
		// decision once per stone face instead of per noisy texel. On meshes the region height is dilated to the
		// farthest from the mean of itself and 4 diagonal neighbours 2 region texels away, keeping the centre's
		// side of the mean: near a stone's border the region averages stone and joint, and the dilation lets the
		// border decide with the stone's centre, so a stone passes or fails as a whole. Terrain skips the taps,
		// which would cost 4 more six-layer blends, and so does a custom height source, which has no texture
		// size to place them.
		// Region and mean are read at mips fixed relative to the height texture's size, not at the mip the
		// screen selects: their offsets count from the mip at which the map is 2048 texels on its long side
		// (so at the default Relief Neighbourhood the region is the map at 512 texels and the mean at 64), the
		// same texels a 2K map shows up close. The decision therefore does not change with distance,
		// resolution or mip bias, and a 4K pack measures the same stone faces as a 2K one. The base height is
		// never coarser than the region, so far columns keep the stones' height.
		[branch] if (SharedData::ssdmSettings.SilhouettesEnabled)
		{
			const float refMipBias = SharedData::ssdmSettings.ReliefReferenceMipBias;
			const float regionMipBias = min(2.0, max(refMipBias - 1.0, 0.0));
#	if defined(LANDSCAPE)
			const float anchorMip = log2(max(maxTexDim, 1.0)) - 11.0;
			const float regionMip = max(anchorMip + regionMipBias, 0.0);
			const float refMip = max(anchorMip + refMipBias, 0.0);
			float baseWeights[6];
			float refWeights[6];
			float regionWeights[6];
			float detailMipLevels[6];
			float refMipLevels[6];
			float regionMipLevels[6];
			[unroll] for (uint layer = 0; layer < 6; layer++)
			{
				baseWeights[layer] = 0.0;
				refWeights[layer] = 0.0;
				regionWeights[layer] = 0.0;
				detailMipLevels[layer] = min(mipLevels[layer], regionMip);
				refMipLevels[layer] = refMip;
				regionMipLevels[layer] = regionMip;
			}
			float baseHeight = GetTerrainHeight(noise, input, resultCoords, detailMipLevels, params, blendFactor, w1, w2, sharedOffset, baseWeights);
			float refHeight = GetTerrainHeight(noise, input, resultCoords, refMipLevels, params, blendFactor, w1, w2, sharedOffset, refWeights);
			float regionHeight = GetTerrainHeight(noise, input, resultCoords, regionMipLevels, params, blendFactor, w1, w2, sharedOffset, regionWeights);
#		if defined(TRUE_PBR)
			baseHeight = baseHeight * scalercp + 0.5;
			refHeight = refHeight * scalercp + 0.5;
			regionHeight = regionHeight * scalercp + 0.5;
#		else
			baseHeight += 0.5;
			refHeight += 0.5;
			regionHeight += 0.5;
#		endif
#	else
#		if defined(EM_PARALLAX_CUSTOM_HEIGHT)
			// A custom height source has no texture to size, so it keeps mips relative to the screen's
			float baseHeight = EMParallaxCustomHeight(resultCoords, mipLevel);
			float refHeight = EMParallaxCustomHeight(resultCoords, mipLevel + refMipBias);
			float regionHeight = EMParallaxCustomHeight(resultCoords, mipLevel + regionMipBias);
			float4 regionTaps = regionHeight;
#		else
			float2 heightDims;
			tex.GetDimensions(heightDims.x, heightDims.y);
			const float anchorMip = log2(max(max(heightDims.x, heightDims.y), 1.0)) - 11.0;
			const float regionMip = max(anchorMip + regionMipBias, 0.0);
			const float refMip = max(anchorMip + refMipBias, 0.0);
			const float detailMip = min(mipLevel, regionMip);
			// Dilation taps on the diagonals, 2 region texels out: fixed relative to the texture like the region
			const float2 tapUV = 2.0 * exp2(regionMip) / max(heightDims, 1.0);
			const float2 tapCoords[4] = { resultCoords - tapUV, resultCoords + float2(tapUV.x, -tapUV.y),
				resultCoords + float2(-tapUV.x, tapUV.y), resultCoords + tapUV };
			float baseHeight;
			float refHeight;
			float regionHeight;
			float4 regionTaps;
#			if defined(TERRAIN_VARIATION)
			[branch] if (applyMeshTV)
			{
				baseHeight = StochasticHeightChannel(tex, texSampler, resultCoords, detailMip, channel, meshOffset);
				refHeight = StochasticHeightChannel(tex, texSampler, resultCoords, refMip, channel, meshOffset);
				regionHeight = StochasticHeightChannel(tex, texSampler, resultCoords, regionMip, channel, meshOffset);
				[unroll] for (uint tap = 0; tap < 4; tap++)
					regionTaps[tap] = StochasticHeightChannel(tex, texSampler, tapCoords[tap], regionMip, channel, meshOffset);
			}
			else
#			endif
			{
				baseHeight = tex.SampleLevel(texSampler, resultCoords, detailMip)[channel];
				refHeight = tex.SampleLevel(texSampler, resultCoords, refMip)[channel];
				regionHeight = tex.SampleLevel(texSampler, resultCoords, regionMip)[channel];
				[unroll] for (uint tap = 0; tap < 4; tap++)
					regionTaps[tap] = tex.SampleLevel(texSampler, tapCoords[tap], regionMip)[channel];
			}
#		endif
			baseHeight = AdjustDisplacementNormalized(baseHeight, params);
			refHeight = AdjustDisplacementNormalized(refHeight, params);
			regionHeight = AdjustDisplacementNormalized(regionHeight, params);
			regionTaps = AdjustDisplacementNormalized(regionTaps, params);
			const float4 tapDistances = abs(regionTaps - refHeight);
			const float regionDistance = max(abs(regionHeight - refHeight), max(max(tapDistances.x, tapDistances.y), max(tapDistances.z, tapDistances.w)));
			regionHeight = refHeight + sign(regionHeight - refHeight) * regionDistance;
#	endif
			baseRelief = float4(baseHeight, refHeight, maxHeight * (1.0 - nearBlendToFar), regionHeight);
		}
#endif
	} else {
#if defined(LANDSCAPE)
		weights[0] = input.LandBlendWeights1.x;
		weights[1] = input.LandBlendWeights1.y;
		weights[2] = input.LandBlendWeights1.z;
		weights[3] = input.LandBlendWeights1.w;
		weights[4] = input.LandBlendWeights2.x;
		weights[5] = input.LandBlendWeights2.y;
#endif
		surfaceHeight = float2(0.5, 0.0);
	}

	return resultCoords;
}

#if !defined(LANDSCAPE)
// https://advances.realtimerendering.com/s2006/Tatarchuk-POM.pdf
// With EM_PARALLAX_CUSTOM_HEIGHT the taps read EMParallaxCustomHeight, and the caller passes sh0 from it.
float GetParallaxSoftShadowMultiplier(float2 coords, float mipLevel, float3 L, float sh0, Texture2D<float4> tex, SamplerState texSampler, uint channel, float quality, float noise, DisplacementParams params, bool applyMeshTV, StochasticOffsets meshOffset)
{
	[branch] if (quality > 0.0)
	{
		sh0 = AdjustDisplacementNormalized(sh0, params);
		uint tapCount = ParallaxShadowTapCount(quality);
		float shadowStrength = ShadowIntensity * (4.0 / tapCount);
		float2 rayDir = L.xy * 0.1 * params.HeightScale;
		float4 multipliers = rcp((float4(1, 2, 3, 4) + noise));
		float4 sh = sh0.xxxx;
#	if defined(EM_PARALLAX_CUSTOM_HEIGHT)
		sh.x = AdjustDisplacementNormalized(EMParallaxCustomHeight(coords + rayDir * multipliers.x, mipLevel), params);
		if (quality > 0.25)
			sh.y = AdjustDisplacementNormalized(EMParallaxCustomHeight(coords + rayDir * multipliers.y, mipLevel), params);
		if (quality > 0.5)
			sh.z = AdjustDisplacementNormalized(EMParallaxCustomHeight(coords + rayDir * multipliers.z, mipLevel), params);
		if (quality > 0.75)
			sh.w = AdjustDisplacementNormalized(EMParallaxCustomHeight(coords + rayDir * multipliers.w, mipLevel), params);
#	else
#		if defined(TERRAIN_VARIATION)
		[branch] if (applyMeshTV)
		{
			sh.x = AdjustDisplacementNormalized(StochasticHeightChannel(tex, texSampler, coords + rayDir * multipliers.x, mipLevel, channel, meshOffset), params);
			if (quality > 0.25)
				sh.y = AdjustDisplacementNormalized(StochasticHeightChannel(tex, texSampler, coords + rayDir * multipliers.y, mipLevel, channel, meshOffset), params);
			if (quality > 0.5)
				sh.z = AdjustDisplacementNormalized(StochasticHeightChannel(tex, texSampler, coords + rayDir * multipliers.z, mipLevel, channel, meshOffset), params);
			if (quality > 0.75)
				sh.w = AdjustDisplacementNormalized(StochasticHeightChannel(tex, texSampler, coords + rayDir * multipliers.w, mipLevel, channel, meshOffset), params);
		}
		else
#		endif
		{
			sh.x = AdjustDisplacementNormalized(tex.SampleLevel(texSampler, coords + rayDir * multipliers.x, mipLevel)[channel], params);
			if (quality > 0.25)
				sh.y = AdjustDisplacementNormalized(tex.SampleLevel(texSampler, coords + rayDir * multipliers.y, mipLevel)[channel], params);
			if (quality > 0.5)
				sh.z = AdjustDisplacementNormalized(tex.SampleLevel(texSampler, coords + rayDir * multipliers.z, mipLevel)[channel], params);
			if (quality > 0.75)
				sh.w = AdjustDisplacementNormalized(tex.SampleLevel(texSampler, coords + rayDir * multipliers.w, mipLevel)[channel], params);
		}
#	endif
		return 1.0 - saturate(dot(max(0, sh - sh0), shadowStrength));
	}
	return 1.0;
}

#endif

#endif  // EXTENDED_MATERIALS_PARALLAX_CORE_HLSLI
