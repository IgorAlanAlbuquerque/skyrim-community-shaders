///////////////////////////////////////////////////////////////////////////////////////////////////////////////////////
// Copyright (C) 2016-2021, Intel Corporation
//
// SPDX-License-Identifier: MIT
///////////////////////////////////////////////////////////////////////////////////////////////////////////////////////
//
// XeGTAO is based on GTAO/GTSO "Jimenez et al. / Practical Real-Time Strategies for Accurate Indirect Occlusion",
// https://www.activision.com/cdn/research/Practical_Real_Time_Strategies_for_Accurate_Indirect_Occlusion_NEW%20VERSION_COLOR.pdf
//
// Implementation:  Filip Strugar (filip.strugar@intel.com), Steve Mccalla <stephen.mccalla@intel.com>         (\_/)
// Version:         (see XeGTAO.h)                                                                            (='.'=)
// Details:         https://github.com/GameTechDev/XeGTAO                                                     (")_(")
//
///////////////////////////////////////////////////////////////////////////////////////////////////////////////////////

#include "ScreenSpaceGI/common.hlsli"

Texture2D<float> srcNDCDepth : register(t0);
// Masks2: .y = Screen Space Displacement Mapping parallax depth offset (game units); read only while SSDMDepthScale > 0
// or SSDM's Amplified depth test runs
Texture2D<float2> srcSSDMDepthOffset : register(t1);

// SSDM's Debug-only SSGI depth test (SSDMDepthTest, active only while the menu is open). Each mode forces a change
// in the working depth too large to miss, so the image proves whether this pass's offset reaches AO and GI.
// Pattern (2): a checkerboard of kPatternCell-pixel cells, alternate cells pushed kPatternDepth game units back
static const uint kPatternCell = 32;       // render pixels
static const float kPatternDepth = 256.0;  // game units: SSGI's default radius, far past its 32-unit thickness
// Amplified (1): the parallax offset times kAmplifyGain, clamped to kAmplifyClamp, ignoring Depth Scale and Max Depth Offset
static const float kAmplifyGain = 64.0;
static const float kAmplifyClamp = 4096.0;  // the stored bound, ScreenSpaceDisplacementMapping::kMaxDepthOffset (HLSL)

RWTexture2D<float> outDepth0 : register(u0);
RWTexture2D<float> outDepth1 : register(u1);
RWTexture2D<float> outDepth2 : register(u2);
RWTexture2D<float> outDepth3 : register(u3);
RWTexture2D<float> outDepth4 : register(u4);

// This is also a good place to do non-linear depth conversion for cases where one wants the 'radius' (effectively the threshold between near-field and far-field GI),
// is required to be non-linear (i.e. very large outdoors environments).
float ClampDepth(float depth)
{
	depth = ScreenToViewDepth(depth);
	return clamp(depth, 0.0, 3.402823466e+38);
}

float DepthMIPFilter(float depth0, float depth1, float depth2, float depth3)
{
#ifdef LINEAR_FILTER
	return (depth0 + depth1 + depth2 + depth3) * 0.25;
#elif defined(MAX_FILTER)
	return max(max(depth0, depth1), max(depth2, depth3));
#elif defined(MIN_FILTER)
	return min(min(depth0, depth1), min(depth2, depth3));
#endif
}

groupshared float g_scratchDepths[8][8];
[numthreads(8, 8, 1)] void main(uint2 dispatchThreadID : SV_DispatchThreadID, uint2 groupThreadID : SV_GroupThreadID) {
	const float2 frameScale = FrameDim * RcpTexDim;

	// MIP 0
	const uint2 baseCoord = dispatchThreadID;
	const uint2 pixCoord = baseCoord * 2;
	const float2 uv = (pixCoord + .5) * RcpFrameDim;

	float4 depths4 = srcNDCDepth.GatherRed(samplerPointClamp, uv * frameScale);
	float depth0 = ClampDepth(depths4.w);
	float depth1 = ClampDepth(depths4.z);
	float depth2 = ClampDepth(depths4.x);
	float depth3 = ClampDepth(depths4.y);

	[branch] if (SSDMDepthTest == 2)
	{
		// Pattern: every non-sky pixel of alternate cells, in the gather order of depth0..3 (w, z, x, y)
		const uint2 cell = pixCoord / kPatternCell;  // the four pixels share a cell: kPatternCell is even
		const float push = ((cell.x + cell.y) & 1) ? kPatternDepth : 0.0;
		depth0 += depths4.w < 1.0 ? push : 0.0;
		depth1 += depths4.z < 1.0 ? push : 0.0;
		depth2 += depths4.x < 1.0 ? push : 0.0;
		depth3 += depths4.y < 1.0 ? push : 0.0;
	}
	else if (SSDMDepthTest == 1)
	{
		// Amplified: the parallax offset as stored, scaled far past any setting
		float4 offsets4 = srcSSDMDepthOffset.GatherGreen(samplerPointClamp, uv * frameScale);
		offsets4 = clamp(offsets4 * kAmplifyGain, -kAmplifyClamp, kAmplifyClamp);
		depth0 = max(depth0 + offsets4.w, 0.0);
		depth1 = max(depth1 + offsets4.z, 0.0);
		depth2 = max(depth2 + offsets4.x, 0.0);
		depth3 = max(depth3 + offsets4.y, 0.0);
	}
	else if (SSDMDepthScale > 0.0)
	{
		// Move parallax-mapped pixels onto the relief they show, so AO and GI see it instead of the polygon.
		// Mirrored by SSDM debugView mode 5 (SSGI Relief), together with DepthMIPFilter's LINEAR_FILTER average
		float4 offsets4 = srcSSDMDepthOffset.GatherGreen(samplerPointClamp, uv * frameScale);
		offsets4 = clamp(offsets4 * SSDMDepthScale, -SSDMMaxDepthOffset, SSDMMaxDepthOffset);
		depth0 = max(depth0 + offsets4.w, 0.0);
		depth1 = max(depth1 + offsets4.z, 0.0);
		depth2 = max(depth2 + offsets4.x, 0.0);
		depth3 = max(depth3 + offsets4.y, 0.0);
	}
	outDepth0[pixCoord + uint2(0, 0)] = depth0;
	outDepth0[pixCoord + uint2(1, 0)] = depth1;
	outDepth0[pixCoord + uint2(0, 1)] = depth2;
	outDepth0[pixCoord + uint2(1, 1)] = depth3;

	// MIP 1
	float dm1 = DepthMIPFilter(depth0, depth1, depth2, depth3);
	outDepth1[baseCoord] = dm1;
	g_scratchDepths[groupThreadID.x][groupThreadID.y] = dm1;

	GroupMemoryBarrierWithGroupSync();

	// MIP 2
	[branch] if (all((groupThreadID.xy % 2) == 0))
	{
		float inTL = g_scratchDepths[groupThreadID.x + 0][groupThreadID.y + 0];
		float inTR = g_scratchDepths[groupThreadID.x + 1][groupThreadID.y + 0];
		float inBL = g_scratchDepths[groupThreadID.x + 0][groupThreadID.y + 1];
		float inBR = g_scratchDepths[groupThreadID.x + 1][groupThreadID.y + 1];

		float dm2 = DepthMIPFilter(inTL, inTR, inBL, inBR);
		outDepth2[baseCoord / 2] = dm2;
		g_scratchDepths[groupThreadID.x][groupThreadID.y] = dm2;
	}

	GroupMemoryBarrierWithGroupSync();

	// MIP 3
	[branch] if (all((groupThreadID.xy % 4) == 0))
	{
		float inTL = g_scratchDepths[groupThreadID.x + 0][groupThreadID.y + 0];
		float inTR = g_scratchDepths[groupThreadID.x + 2][groupThreadID.y + 0];
		float inBL = g_scratchDepths[groupThreadID.x + 0][groupThreadID.y + 2];
		float inBR = g_scratchDepths[groupThreadID.x + 2][groupThreadID.y + 2];

		float dm3 = DepthMIPFilter(inTL, inTR, inBL, inBR);
		outDepth3[baseCoord / 4] = dm3;
		g_scratchDepths[groupThreadID.x][groupThreadID.y] = dm3;
	}

	GroupMemoryBarrierWithGroupSync();

	// MIP 4
	[branch] if (all((groupThreadID.xy % 8) == 0))
	{
		float inTL = g_scratchDepths[groupThreadID.x + 0][groupThreadID.y + 0];
		float inTR = g_scratchDepths[groupThreadID.x + 4][groupThreadID.y + 0];
		float inBL = g_scratchDepths[groupThreadID.x + 0][groupThreadID.y + 4];
		float inBR = g_scratchDepths[groupThreadID.x + 4][groupThreadID.y + 4];

		float dm4 = DepthMIPFilter(inTL, inTR, inBL, inBR);
		outDepth4[baseCoord / 8] = dm4;
		//g_scratchDepths[ groupThreadID.x ][ groupThreadID.y ] = dm4;
	}
}