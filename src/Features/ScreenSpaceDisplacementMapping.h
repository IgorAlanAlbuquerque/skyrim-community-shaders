#pragma once

#include "Buffer.h"
#include "Feature.h"

/**
 * @brief Gives screen-space effects the depth of the parallax relief instead of the flat polygon.
 *
 * Extended Materials' parallax occlusion mapping (POM) already finds, per pixel, the heightfield
 * point the surface shows; it only shifts the texture lookup, so depth-based screen-space effects
 * keep seeing the mesh plane. With this feature loaded, Lighting.hlsl rebuilds that point's
 * view-space depth from the POM result (the shifted UV plus the heightfield height, converted to
 * world units through the screen-space UV Jacobian) and stores the offset from the polygon in
 * Masks2.y, which Deferred widens to R16G16_FLOAT for it.
 *
 * Screen Space GI adds the offset to its working depth in the depth prefilter, so its AO and GI
 * (and every later SSGI pass, which all read that working depth) follow the relief. The offset itself
 * never touches the real depth buffer, so early-Z, shadows, fog and the rest of the pipeline are
 * unaffected by it.
 *
 * The offset is exact for what POM shades, so it needs no ray-march, temporal accumulation or blur
 * of its own, and it is as stable as POM itself.
 *
 * Silhouettes: when enabled at startup, Masks2 widens to R16G16B16A16_FLOAT and Lighting.hlsl also
 * writes the relief protrusion above each polygon point (.z). After the deferred composite, a scatter
 * pass walks each relief column (polygon point to heightfield top, along the depth-reconstructed
 * geometric normal) in screen space and claims background pixels behind a depth discontinuity; a
 * resolve pass copies colour, motion vectors and the normal texel from the claiming pixel. Only relief
 * above the mesh plane protrudes, so bricks stand out past an edge while mortar stays at it. A depth
 * pass (WriteSilhouetteDepth) then writes the extensions' depth into the main depth-stencil and
 * refreshes the depth copy from it, so temporal AA, volumetric lighting, water and transparents treat
 * the extended pixels as the object; the depth buffer changes only there.
 * Design: docs/development/ssdm-silhouette-spec.md.
 */
struct ScreenSpaceDisplacementMapping : Feature
{
	virtual inline std::string GetName() override { return "Screen Space Displacement Mapping"; }
	virtual std::string GetDisplayName() override { return T("feature.screen_space_displacement_mapping.name", "Screen Space Displacement Mapping"); }
	virtual inline std::string GetShortName() override { return "ScreenSpaceDisplacementMapping"; }
	virtual inline std::string_view GetShaderDefineName() override { return "SCREEN_SPACE_DISPLACEMENT_MAPPING"; }
	virtual inline bool HasShaderDefine(RE::BSShader::Type t) override { return t == RE::BSShader::Type::Lighting; }
	virtual std::string_view GetCategory() const override { return FeatureCategories::kMaterials; }

	/** @brief Returns a localized description and list of key features for the UI summary panel. */
	virtual std::pair<std::string, std::vector<std::string>> GetFeatureSummary() override
	{
		return { T("feature.screen_space_displacement_mapping.description",
					 "Gives screen-space effects the depth of parallax-mapped relief, so ambient occlusion and indirect lighting follow the bricks, stones and cracks instead of the flat polygon underneath."),
			{ T("feature.screen_space_displacement_mapping.key_feature_1", "Exact per-pixel depth from Extended Materials' parallax"),
				T("feature.screen_space_displacement_mapping.key_feature_2", "Screen Space GI ambient occlusion and indirect lighting follow the relief"),
				T("feature.screen_space_displacement_mapping.key_feature_3", "No extra passes: the depth comes from the parallax already computed"),
				T("feature.screen_space_displacement_mapping.key_feature_depth", "The real depth buffer changes only where silhouettes extend an outline") } };
	}

	/** @brief Draws the ImGui settings UI and notes any missing feature it depends on. */
	virtual void DrawSettings() override;

	virtual bool HasDebugSection() const override { return true; }
	/** @brief Draws the depth offset visualisation (red = raised, blue = recessed, black = none). */
	virtual void DrawDebugSection() override;

	/** @brief Drops the debug view and silhouette shaders so they recompile on next use. */
	virtual void ClearShaderCache() override;

	/**
	 * @brief Renders the Debug section visualisation (depth offset, protrusion or silhouette coverage)
	 * while it is enabled.
	 *
	 * Called from Deferred::DeferredPasses right after DrawSilhouettes(), where Masks2 and the
	 * silhouette claims hold this frame's data, and before WriteSilhouetteDepth(), so it reads the depth
	 * the scatter saw. Allocates its textures on first use, so it costs nothing while the view is off.
	 */
	void DrawDebugView();

	virtual void LoadSettings(json& o_json) override;
	virtual void SaveSettings(json& o_json) override;
	virtual void RestoreDefaultSettings() override;

	/**
	 * @brief True when Screen Space GI should read the parallax depth offset this frame.
	 *
	 * Requires this feature, Extended Materials (which produces the offset) and Screen Space GI to be
	 * loaded, and the SSGI option to be on with a non-zero depth scale.
	 */
	bool IsSSGIDepthActive() const;

	/**
	 * @brief True when the silhouette passes run this frame.
	 *
	 * Requires this feature and Extended Materials to be loaded, the 4-channel Masks2 to have been
	 * allocated at startup, silhouettes enabled with a non-zero strength, and no shader failure.
	 */
	bool IsSilhouetteActive() const;

	/**
	 * @brief Whether the Debug section is showing the Relief channel this frame.
	 *
	 * While it does, the material pass writes the region relief to Masks2.z in place of the silhouette
	 * contour height, so DrawSilhouettes() pauses rather than drawing silhouettes from the wrong value.
	 */
	bool IsReliefDebugActive() const;

	/**
	 * @brief Extends relief outlines: copies the main target, scatters relief columns into the claim
	 * texture, then resolves claimed pixels from their source pixel.
	 *
	 * Called from Deferred::DeferredPasses after the deferred composite. No-op when
	 * IsSilhouetteActive() is false or IsReliefDebugActive() is true; creates its shaders and textures on
	 * first use.
	 */
	void DrawSilhouettes();

	/**
	 * @brief Writes the depth of the extended area into the main depth-stencil and refreshes the depth copy
	 * from it, so later passes (temporal AA, volumetric lighting, water, transparents) see the extensions as
	 * the object rather than the background behind them.
	 *
	 * Called from Deferred::DeferredPasses after DrawDebugView(), which reads the depth the scatter saw.
	 * No-op unless DrawSilhouettes() drew this frame. Restores the pipeline state it changes.
	 */
	void WriteSilhouetteDepth();

	/**
	 * @brief Whether Masks2 was created with the protrusion channel (.z).
	 *
	 * Set once by Deferred::SetupResources from settings.EnableSilhouettes; enabling silhouettes later
	 * needs a restart to change it.
	 */
	bool silhouetteTargetsAllocated = false;

	/** @brief Settings schema version. Bumped when a value's meaning or calibrated default changes so saved configs migrate once. */
	static constexpr uint kReliefRuleVersion = 4;
	/** @brief First schema version with ReliefThreshold in game units; older saves reset it. */
	static constexpr uint kReliefThresholdUnitsVersion = 3;

	struct Settings
	{
		bool EnableSSGIDepth = true;                  // Feed the parallax depth to Screen Space GI
		float DepthScale = 1.0f;                      // Multiplier on the parallax depth offset as Screen Space GI sees it
		float MaxDepthOffset = 32.0f;                 // Clamp on the offset, in game units
		bool EnableSilhouettes = true;                // Extend relief outlines; enabling it needs a restart if the game started with it off
		float SilhouetteScale = 1.0f;                 // Multiplier on the protrusion height
		uint MaxSilhouettePixels = 64;                // Longest column walk, in pixels
		float EdgeThresholdMin = 2.5f;                // Smallest depth jump, game units, that counts as an outline
		float MaxDistance = 4096.0f;                  // No silhouettes beyond this view depth, game units
		float ReliefThreshold = 0.25f;                // Game units a region must stand out from its local mean before it can extend an outline
		uint ReliefNeighbourhood = 5;                 // Mip of the local relief mean above a 2K-equivalent map: 5 averages the map down to 64 texels, each step doubles the area
		uint SilhouetteTextureSource = 1;             // Where extended relief takes its colour: 0 Mirrored, 1 Edge
		uint ReliefRuleVersion = kReliefRuleVersion;  // Schema version of the saved settings; drives the one-time migration in LoadSettings
	} settings;

	/** @brief Mirrors SharedData::SSDMSettings in SharedData.hlsli (FeatureData, b6); order matters. */
	struct alignas(16) CommonBufferData
	{
		float ReliefThreshold;
		float ReliefReferenceMipBias;
		uint SilhouettesEnabled;
		uint ReliefDebug;  // 1 while the Debug section shows the Relief channel: Masks2.z then holds region relief
	};
	STATIC_ASSERT_ALIGNAS_16(CommonBufferData);

	/**
	 * @brief Values Lighting.hlsl needs for the silhouette relief rule; all zero unless loaded.
	 *
	 * SilhouettesEnabled also gates the extra reference height taps in the material pass, so they cost
	 * nothing while silhouettes are off.
	 */
	CommonBufferData GetCommonBufferData() const;

	/** @brief Slider ranges, also used to sanitize loaded settings. */
	static constexpr float kMinDepthScale = 0.0f;
	static constexpr float kMaxDepthScale = 2.0f;
	static constexpr float kMinMaxDepthOffset = 1.0f;
	static constexpr float kMaxMaxDepthOffset = 128.0f;
	static constexpr float kMinSilhouetteScale = 0.0f;
	static constexpr float kMaxSilhouetteScale = 2.0f;
	static constexpr uint kMinSilhouettePixels = 1;
	static constexpr uint kMaxSilhouettePixels = 127;  // the claim packs offsets as signed 8-bit
	static constexpr float kMinEdgeThreshold = 1.0f;
	static constexpr float kMaxEdgeThreshold = 64.0f;
	static constexpr float kMinMaxDistance = 512.0f;
	static constexpr float kMaxMaxDistance = 16384.0f;
	static constexpr float kMinReliefThreshold = 0.0f;
	static constexpr float kMaxReliefThreshold = 8.0f;  // game units
	static constexpr uint kMinReliefNeighbourhood = 1;
	static constexpr uint kMaxReliefNeighbourhood = 8;

	/** @brief Values of Settings::SilhouetteTextureSource; mirror kTextureSource* in silhouetteCommon.hlsli. */
	static constexpr uint kSilhouetteTextureMirrored = 0;  // continue the surface's texture past the outline
	static constexpr uint kSilhouetteTextureEdge = 1;      // repeat the column's edge pixel (spec 001 behaviour)

private:
	/** @brief Mirrors SilhouetteCB in silhouetteCommon.hlsli. */
	struct alignas(16) SilhouetteCB
	{
		float SilhouetteScale;
		uint MaxSilhouettePixels;
		float EdgeThresholdMin;
		float EdgeThresholdScale;
		float DepthBias;
		float MaxDistance;
		float FadeRange;
		uint TextureSource;  // Settings::SilhouetteTextureSource
		float StackGap;      // multiple of max(|C|, EdgeThresholdMin) within which a parallel surface just behind an outline is a stacked sheet
		float pad1[3];
	};
	STATIC_ASSERT_ALIGNAS_16(SilhouetteCB);

	/** @brief Compiles the silhouette compute shaders and the depth pass's shaders; sets silhouetteShaderFailed on failure. */
	void CompileSilhouetteShaders();

	/**
	 * @brief Creates or resizes the claim texture and the source copies to the main target, and creates the
	 * depth pass's states once; false if unavailable.
	 */
	bool EnsureSilhouetteResources();

	/** @brief Creates the depth pass's depth-stencil, blend and rasterizer states once. */
	void EnsureSilhouetteDepthStates();

	eastl::unique_ptr<Texture2D> texSilhouette = nullptr;
	// Copies of the resolve's sources: UAVs of these formats cannot be read in D3D11, and reading the
	// targets being written would race with pixels the resolve is updating
	eastl::unique_ptr<Texture2D> texMainCopy = nullptr;
	eastl::unique_ptr<Texture2D> texMotionVectorsCopy = nullptr;
	eastl::unique_ptr<Texture2D> texNormalsCopy = nullptr;
	eastl::unique_ptr<ConstantBuffer> silhouetteCB = nullptr;
	winrt::com_ptr<ID3D11ComputeShader> silhouetteScatterCS = nullptr;
	winrt::com_ptr<ID3D11ComputeShader> silhouetteResolveCS = nullptr;
	// Depth pass (WriteSilhouetteDepth): full-screen triangle writing SV_Depth, no colour
	winrt::com_ptr<ID3D11VertexShader> silhouetteDepthVS = nullptr;
	winrt::com_ptr<ID3D11PixelShader> silhouetteDepthPS = nullptr;
	winrt::com_ptr<ID3D11DepthStencilState> silhouetteDepthState = nullptr;
	winrt::com_ptr<ID3D11BlendState> silhouetteDepthBlendState = nullptr;
	winrt::com_ptr<ID3D11RasterizerState> silhouetteDepthRasterizerState = nullptr;
	bool silhouetteShaderFailed = false;
	bool silhouettesDrawnThisFrame = false;  // set by DrawSilhouettes, consumed by WriteSilhouetteDepth

	/** @brief Mirrors DebugViewCB in debugView.cs.hlsl. */
	struct alignas(16) DebugViewCB
	{
		float VisualRange;
		uint Mode;                 // 0 depth offset, 1 contour height, 2 silhouette coverage, 3 contour decision, 4 relief
		float ReliefThreshold;     // mode 4: game units above which a region is marked green
		uint PreviousClaimsValid;  // mode 2: texPreviousClaims holds last frame's claims
	};
	STATIC_ASSERT_ALIGNAS_16(DebugViewCB);

	bool showDebugView = false;
	int debugChannel = 0;  // 0 depth offset (Masks2.y), 1 protrusion (signed Masks2.z), 2 contour, 3 relief
	bool showSilhouetteCoverage = false;
	float debugVisualRange = 8.0f;  // Game units shown at full brightness
	float debugViewScale = 0.3f;

	eastl::unique_ptr<Texture2D> texDebugView = nullptr;
	// Last frame's claims, for the Coverage channel's unstable marks; allocated and copied only while it is shown
	eastl::unique_ptr<Texture2D> texPreviousClaims = nullptr;
	bool previousClaimsValid = false;
	eastl::unique_ptr<ConstantBuffer> debugViewCB = nullptr;
	winrt::com_ptr<ID3D11ComputeShader> debugViewCS = nullptr;
	bool debugViewShaderFailed = false;
};
