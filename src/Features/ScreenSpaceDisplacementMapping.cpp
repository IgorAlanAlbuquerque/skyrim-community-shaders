#include "ScreenSpaceDisplacementMapping.h"

#include "CSEditor/SceneManager/SceneWidgetInterceptor.h"
#include "Deferred.h"
#include "Features/ExtendedMaterials.h"
#include "Features/ScreenSpaceGI.h"
#include "Globals.h"
#include "I18n/I18n.h"
#include "Menu.h"
#include "Menu/ThemeManager.h"
#include "Profiler.h"
#include "State.h"
#include "Utils/D3D.h"
#include "Utils/DebugSection.h"
#include "Utils/Game.h"
#include "Utils/UI.h"

#include <numbers>

#define I18N_KEY_PREFIX "feature.screen_space_displacement_mapping."

NLOHMANN_DEFINE_TYPE_NON_INTRUSIVE_WITH_DEFAULT(
	ScreenSpaceDisplacementMapping::Settings,
	EnableSSGIDepth,
	DepthScale,
	MaxDepthOffset,
	EnableSilhouettes,
	SilhouetteScale,
	MaxSilhouettePixels,
	EdgeThresholdMin,
	MaxDistance,
	ReliefThreshold,
	ReliefNeighbourhood,
	SilhouetteTextureSource,
	ReliefRuleVersion)

namespace
{
	// Fixed silhouette tuning (data-model.md §5): the edge test scales with the protrusion so tall relief
	// cannot claim pixels of its own surface, and the bias keeps a column from claiming pixels it merely touches.
	constexpr float kEdgeThresholdScale = 2.0f;
	constexpr float kSilhouetteDepthBias = 1.0f;
	constexpr float kFadeRangeFraction = 0.25f;
	// A stone's outline is not extended when the background just past it is a parallel surface closer behind
	// it than this many times its relief (or the Outline Depth Gap): overlapping tiles, shingles and planks,
	// whose tips would otherwise grow longer and repeat on the row below.
	constexpr float kStackGap = 4.0f;
}

ScreenSpaceDisplacementMapping::CommonBufferData ScreenSpaceDisplacementMapping::GetCommonBufferData() const
{
	CommonBufferData data{};
	if (loaded) {
		data.ReliefThreshold = settings.ReliefThreshold;
		data.ReliefReferenceMipBias = static_cast<float>(settings.ReliefNeighbourhood);
		data.SilhouettesEnabled = (silhouetteTargetsAllocated && settings.EnableSilhouettes && settings.SilhouetteScale > 0.0f) ? 1u : 0u;
		// The debug view keeps running after the menu closes, so only feed it the relief while the menu is open:
		// gameplay must never see the region relief in Masks2.z in place of the silhouette protrusion
		data.ReliefDebug = IsReliefDebugActive() ? 1u : 0u;
	}
	return data;
}

bool ScreenSpaceDisplacementMapping::IsSilhouetteActive() const
{
	return loaded &&
	       silhouetteTargetsAllocated &&
	       settings.EnableSilhouettes &&
	       settings.SilhouetteScale > 0.0f &&
	       globals::features::extendedMaterials.loaded &&
	       !silhouetteShaderFailed;
}

bool ScreenSpaceDisplacementMapping::IsReliefDebugActive() const
{
	return loaded && globals::menu->IsOpen() && showDebugView && debugChannel == 3 && silhouetteTargetsAllocated;
}

bool ScreenSpaceDisplacementMapping::IsSSGIDepthActive() const
{
	return loaded &&
	       settings.EnableSSGIDepth &&
	       settings.DepthScale > 0.0f &&
	       globals::features::extendedMaterials.loaded &&
	       globals::features::screenSpaceGI.loaded;
}

void ScreenSpaceDisplacementMapping::DrawSettings()
{
	if (!globals::features::extendedMaterials.loaded)
		Util::Text::WrappedWarning("%s", T(TKEY("requires_extended_materials"), "Requires Extended Materials: the depth comes from its parallax."));
	if (!globals::features::screenSpaceGI.loaded)
		Util::Text::WrappedWarning("%s", T(TKEY("requires_ssgi"), "Requires Screen Space GI, which is currently the only effect that reads the parallax depth."));

	ImGui::Checkbox(T(TKEY("enable_ssgi_depth"), "Apply to Screen Space GI"), &settings.EnableSSGIDepth);
	if (auto _tt = Util::HoverTooltipWrapper()) {
		ImGui::Text("%s", T(TKEY("enable_ssgi_depth_tooltip"),
							  "Screen Space GI computes ambient occlusion and indirect lighting on the depth of the parallax relief "
							  "instead of the flat polygon, so crevices between bricks and stones are occluded."));
	}

	{
		auto _ = Util::DisableGuard(!settings.EnableSSGIDepth);

		ImGui::SliderFloat(T(TKEY("depth_scale"), "Depth Scale"), &settings.DepthScale, kMinDepthScale, kMaxDepthScale, "%.2f", ImGuiSliderFlags_AlwaysClamp);
		if (auto _tt = Util::HoverTooltipWrapper()) {
			ImGui::Text("%s", T(TKEY("depth_scale_tooltip"),
								  "How deep the relief looks to screen-space effects. 1 matches the parallax as rendered; "
								  "0 turns the effect off."));
		}

		ImGui::SliderFloat(T(TKEY("max_depth_offset"), "Max Depth Offset"), &settings.MaxDepthOffset, kMinMaxDepthOffset, kMaxMaxDepthOffset, "%.1f", ImGuiSliderFlags_AlwaysClamp);
		if (auto _tt = Util::HoverTooltipWrapper()) {
			ImGui::Text("%s", T(TKEY("max_depth_offset_tooltip"),
								  "Largest distance, in game units, a pixel may move in front of or behind its polygon. "
								  "Guards against extreme parallax height scales."));
		}
	}

	ImGui::SeparatorText(T(TKEY("silhouettes"), "Silhouettes"));

	ImGui::Checkbox(T(TKEY("enable_silhouettes"), "Enable Silhouettes"), &settings.EnableSilhouettes);
	if (auto _tt = Util::HoverTooltipWrapper()) {
		ImGui::Text("%s", T(TKEY("enable_silhouettes_tooltip"),
							  "Extends the outlines of parallax-mapped surfaces with their relief: bricks and stones stand out past "
							  "an edge while the joints between them stay recessed. Enabling it needs a restart if the game was "
							  "started with it off."));
	}

	{
		auto _ = Util::DisableGuard(!settings.EnableSilhouettes);

		ImGui::SliderFloat(T(TKEY("silhouette_scale"), "Silhouette Strength"), &settings.SilhouetteScale, kMinSilhouetteScale, kMaxSilhouetteScale, "%.2f", ImGuiSliderFlags_AlwaysClamp);
		if (auto _tt = Util::HoverTooltipWrapper()) {
			ImGui::Text("%s", T(TKEY("silhouette_scale_tooltip"),
								  "How far stones stand out past an outline and how deep joints cut into it. 1 matches the parallax height; 0 keeps the outline straight."));
		}

		ImGui::SliderFloat(T(TKEY("relief_threshold"), "Relief Threshold"), &settings.ReliefThreshold, kMinReliefThreshold, kMaxReliefThreshold, "%.2f", ImGuiSliderFlags_AlwaysClamp);
		if (auto _tt = Util::HoverTooltipWrapper()) {
			ImGui::Text("%s", T(TKEY("relief_threshold_tooltip"),
								  "How far, in game units, a region of the surface must stand out from (or sink below) the relief around it before "
								  "it can extend (or cut into) an outline. Measured on the relief the parallax draws, so the same value works with any texture "
								  "pack. Raise it if smooth objects such as tree trunks grow a fringe; lower it if walls lose their notches."));
		}

		uint minNeighbourhood = kMinReliefNeighbourhood;
		uint maxNeighbourhood = kMaxReliefNeighbourhood;
		ImGui::SliderScalar(T(TKEY("relief_neighbourhood"), "Relief Neighbourhood"), ImGuiDataType_U32, &settings.ReliefNeighbourhood, &minNeighbourhood, &maxNeighbourhood, "%u", ImGuiSliderFlags_AlwaysClamp);
		if (auto _tt = Util::HoverTooltipWrapper()) {
			ImGui::Text("%s", T(TKEY("relief_neighbourhood_tooltip"),
								  "Size of the area a point is compared with, each step doubling it. Raise it if large flat bricks only extend "
								  "near their joints; lower it if smooth objects such as tree trunks start to fringe."));
		}

		uint minPixels = kMinSilhouettePixels;
		uint maxPixels = kMaxSilhouettePixels;
		ImGui::SliderScalar(T(TKEY("max_silhouette_pixels"), "Max Silhouette Length"), ImGuiDataType_U32, &settings.MaxSilhouettePixels, &minPixels, &maxPixels, "%u px", ImGuiSliderFlags_AlwaysClamp);
		if (auto _tt = Util::HoverTooltipWrapper()) {
			ImGui::Text("%s", T(TKEY("max_silhouette_pixels_tooltip"),
								  "Longest distance, in pixels, a stone may extend past an outline; joints cut in by at most this or 63 px, whichever is "
								  "smaller. Higher values cost more where large relief meets an outline up close."));
		}

		const char* textureSources[] = { T(TKEY("silhouette_texture_mirrored"), "Mirrored"), T(TKEY("silhouette_texture_edge"), "Edge") };
		int textureSource = static_cast<int>(std::min(settings.SilhouetteTextureSource, kSilhouetteTextureEdge));
		if (ImGui::Combo(T(TKEY("silhouette_texture_source"), "Silhouette Texture"), &textureSource, textureSources, IM_ARRAYSIZE(textureSources)))
			settings.SilhouetteTextureSource = static_cast<uint>(std::clamp(textureSource, 0, static_cast<int>(kSilhouetteTextureEdge)));
		if (auto _tt = Util::HoverTooltipWrapper()) {
			ImGui::Text("%s", T(TKEY("silhouette_texture_source_tooltip"),
								  "Where extended relief takes its texture from. Mirrored continues the surface's own texture past the outline; "
								  "Edge repeats the edge pixel (sharper only on flat-coloured surfaces)."));
		}

		ImGui::SliderFloat(T(TKEY("edge_threshold_min"), "Outline Depth Gap"), &settings.EdgeThresholdMin, kMinEdgeThreshold, kMaxEdgeThreshold, "%.1f", ImGuiSliderFlags_AlwaysClamp);
		if (auto _tt = Util::HoverTooltipWrapper()) {
			ImGui::Text("%s", T(TKEY("edge_threshold_min_tooltip"),
								  "Smallest depth jump, in game units, behind a surface that counts as an outline. Raise it if relief spills over adjoining floors or walls."));
		}

		ImGui::SliderFloat(T(TKEY("max_distance"), "Max Distance"), &settings.MaxDistance, kMinMaxDistance, kMaxMaxDistance, "%.0f", ImGuiSliderFlags_AlwaysClamp);
		if (auto _tt = Util::HoverTooltipWrapper()) {
			ImGui::Text("%s", T(TKEY("max_distance_tooltip"),
								  "Silhouettes fade out over the last quarter of this distance, in game units, and are off beyond it."));
		}
	}

	if (settings.EnableSilhouettes && !silhouetteTargetsAllocated)
		ImGui::TextColored(globals::menu->GetTheme().StatusPalette.RestartNeeded, "%s", T(TKEY("silhouettes_restart_to_enable"), "Requires restart to enable silhouettes."));
	if (silhouetteShaderFailed)
		Util::Text::WrappedError("%s", T(TKEY("silhouette_shader_failed"), "The silhouette shaders failed to compile; silhouettes are disabled. See the log."));
}

void ScreenSpaceDisplacementMapping::DrawDebugSection()
{
	// The visualisation has no scene-context meaning, so hide it while a Scene Manager replica borrows this panel
	if (SceneWidgetInterceptor::IsArmed())
		return;

	Util::DebugSection section;
	if (!section)
		return;

	section.Hint(T(TKEY("debug_hint"),
		"Depth offset: red is closer than the polygon (raised relief), blue farther (recessed), black no parallax. "
		"Protrusion: green, only relief that stands out enough from its surroundings to extend outlines (Relief Threshold); red marks what lies below the local relief level and cuts in (joints, a stone's lower edge). "
		"On an outline, a stone's bump spans its green plus the red of the joint beside it: its height above that joint. "
		"Coverage: pixels silhouettes added to outlines, cyan where they continue the surface's texture, magenta where they repeat the edge pixel because the surface to mirror turns away (or Edge is selected), violet where it lies outside the view, orange where a joint cuts in; red marks holes where the background shows between extensions, yellow pixels whose coverage changed since the last frame (with temporal AA, expected only along an extension's outer edge). "
		"Contour: on outlines, green where a stone extends, red where a joint cuts in, grey where either was skipped (a sheet just behind, a stone under half a pixel near the camera, a thin structure, no background to show, or a joint on a wall seen along its length), blue where the surface's orientation cannot be trusted (thin, curved or cut off on both sides). "
		"Relief: how far each region stands out (yellow) or sinks (blue), in game units (Visual Range = full brightness), counting its neighbours a few texels away so a stone's edge shows its centre's colour; green for stones and red for joints that pass Relief Threshold. While shown, silhouettes are paused: the relief takes the place of their contour height."));

	ImGui::Checkbox(T(TKEY("show_depth_offset"), "Show Depth Offset"), &showDebugView);
	const char* channels[] = { T(TKEY("debug_channel_depth_offset"), "Depth Offset"), T(TKEY("debug_channel_protrusion"), "Protrusion"),
		T(TKEY("debug_channel_contour"), "Contour"), T(TKEY("debug_channel_relief"), "Relief") };
	ImGui::Combo(T(TKEY("debug_channel"), "Channel"), &debugChannel, channels, IM_ARRAYSIZE(channels));
	ImGui::Checkbox(T(TKEY("show_silhouette_coverage"), "Show Silhouette Coverage"), &showSilhouetteCoverage);
	if (auto _tt = Util::HoverTooltipWrapper()) {
		ImGui::Text("%s", T(TKEY("show_silhouette_coverage_tooltip"), "Overrides the channel while silhouettes are running this frame."));
	}
	ImGui::SliderFloat(T(TKEY("visual_range"), "Visual Range"), &debugVisualRange, 0.5f, 64.0f, "%.1f", ImGuiSliderFlags_AlwaysClamp);
	if (auto _tt = Util::HoverTooltipWrapper()) {
		ImGui::Text("%s", T(TKEY("visual_range_tooltip"), "Offset, in game units, shown at full brightness."));
	}
	ImGui::SliderFloat(T(TKEY("view_resize"), "View Resize"), &debugViewScale, 0.1f, 1.0f, "%.2f", ImGuiSliderFlags_AlwaysClamp);

	if (debugViewShaderFailed)
		Util::Text::WrappedError("%s", T(TKEY("debug_shader_failed"), "The debug view shader failed to compile; see the log."));

	if (showDebugView || showSilhouetteCoverage)
		BUFFER_VIEWER_NODE(texDebugView, debugViewScale)
}

#undef I18N_KEY_PREFIX

void ScreenSpaceDisplacementMapping::ClearShaderCache()
{
	debugViewCS = nullptr;
	debugViewShaderFailed = false;
	silhouetteScatterCS = nullptr;
	silhouetteResolveCS = nullptr;
	silhouetteDepthVS = nullptr;
	silhouetteDepthPS = nullptr;
	silhouetteShaderFailed = false;
}

void ScreenSpaceDisplacementMapping::DrawDebugView()
{
	if (!(showDebugView || showSilhouetteCoverage) || !loaded || debugViewShaderFailed)
		return;

	// Coverage needs this frame's claims and contour needs this frame's silhouette constants, which exist
	// only while the silhouette passes run; without them the contour channel falls back to protrusion
	const bool silhouetteData = IsSilhouetteActive() && !IsReliefDebugActive() && texSilhouette && silhouetteCB;
	const bool coverage = showSilhouetteCoverage && silhouetteData;
	// Channel 3 (relief) reads Masks2.z, written by the material pass while ReliefDebug is set, so it needs
	// no silhouette bindings; coverage (2) and contour (3) do. Channel 2 (contour) falls back to protrusion
	// without this frame's silhouette data.
	const uint mode = coverage ? 2u :
	                             (debugChannel == 3 ? 4u :
													  (debugChannel == 2 ? (silhouetteData ? 3u : 1u) : static_cast<uint>(std::clamp(debugChannel, 0, 1))));
	const bool silhouetteBindings = mode == 2 || mode == 3;

	auto renderer = globals::game::renderer;
	auto context = globals::d3d::context;
	const auto& masks2 = renderer->GetRuntimeData().renderTargets[MASKS2];
	if (!masks2.SRV || !masks2.texture)
		return;

	D3D11_TEXTURE2D_DESC masks2Desc;
	masks2.texture->GetDesc(&masks2Desc);

	if (!texDebugView || texDebugView->desc.Width != masks2Desc.Width || texDebugView->desc.Height != masks2Desc.Height) {
		D3D11_TEXTURE2D_DESC texDesc = {
			.Width = masks2Desc.Width,
			.Height = masks2Desc.Height,
			.MipLevels = 1,
			.ArraySize = 1,
			.Format = DXGI_FORMAT_R8G8B8A8_UNORM,
			.SampleDesc = { 1, 0 },
			.Usage = D3D11_USAGE_DEFAULT,
			.BindFlags = D3D11_BIND_SHADER_RESOURCE | D3D11_BIND_UNORDERED_ACCESS,
			.CPUAccessFlags = 0,
			.MiscFlags = 0
		};
		texDebugView = eastl::make_unique<Texture2D>(texDesc, "SSDM::DebugView");
		texDebugView->CreateSRV({ .Format = texDesc.Format, .ViewDimension = D3D11_SRV_DIMENSION_TEXTURE2D, .Texture2D = { .MostDetailedMip = 0, .MipLevels = 1 } });
		texDebugView->CreateUAV({ .Format = texDesc.Format, .ViewDimension = D3D11_UAV_DIMENSION_TEXTURE2D, .Texture2D = { .MipSlice = 0 } });
	}

	if (!debugViewCB)
		debugViewCB = eastl::make_unique<ConstantBuffer>(ConstantBufferDesc<DebugViewCB>(), "SSDM::DebugViewCB");

	if (!debugViewCS) {
		debugViewCS.attach(reinterpret_cast<ID3D11ComputeShader*>(
			Util::CompileShader(L"Data\\Shaders\\ScreenSpaceDisplacementMapping\\debugView.cs.hlsl", {}, "cs_5_0")));
		if (!debugViewCS) {
			debugViewShaderFailed = true;
			logger::error("[SSDM] Failed to compile debugView.cs.hlsl");
			return;
		}
	}

	// Coverage marks pixels whose claimed state changed since the last frame it was shown, so it keeps a copy
	// of the claims; nothing is allocated or copied while it is off
	if (coverage) {
		const auto& claimDesc = texSilhouette->desc;
		if (!texPreviousClaims || texPreviousClaims->desc.Width != claimDesc.Width || texPreviousClaims->desc.Height != claimDesc.Height) {
			D3D11_TEXTURE2D_DESC texDesc = claimDesc;
			texDesc.BindFlags = D3D11_BIND_SHADER_RESOURCE;
			texPreviousClaims = eastl::make_unique<Texture2D>(texDesc, "SSDM::PreviousClaims");
			texPreviousClaims->CreateSRV({ .Format = texDesc.Format, .ViewDimension = D3D11_SRV_DIMENSION_TEXTURE2D, .Texture2D = { .MostDetailedMip = 0, .MipLevels = 1 } });
			previousClaimsValid = false;
		}
	} else {
		previousClaimsValid = false;
	}

	debugViewCB->Update(DebugViewCB{ .VisualRange = debugVisualRange, .Mode = mode, .ReliefThreshold = settings.ReliefThreshold, .PreviousClaimsValid = previousClaimsValid ? 1u : 0u });

	// Coverage applies the resolve's colour-source rule and contour the scatter's decision, so both need the
	// depth and the silhouette constants; silhouetteCB still holds this frame's values because
	// DrawSilhouettes runs first, and the depth copy still holds the depth the scatter saw because
	// WriteSilhouetteDepth runs after this
	ID3D11ShaderResourceView* srvs[4] = { masks2.SRV, coverage ? texSilhouette->srv.get() : nullptr, silhouetteBindings ? Util::GetCurrentSceneDepthSRV() : nullptr,
		coverage ? texPreviousClaims->srv.get() : nullptr };
	ID3D11UnorderedAccessView* uav = texDebugView->uav.get();
	ID3D11Buffer* cbs[2] = { silhouetteBindings ? silhouetteCB->CB() : nullptr, debugViewCB->CB() };
	ID3D11Buffer* sharedData = silhouetteBindings ? globals::state->sharedDataCB->CB() : nullptr;
	ID3D11Buffer* perFrame = silhouetteBindings ? *globals::game::perFrame : nullptr;
	context->CSSetShaderResources(0, 4, srvs);
	context->CSSetUnorderedAccessViews(0, 1, &uav, nullptr);
	context->CSSetConstantBuffers(0, 2, cbs);
	context->CSSetConstantBuffers(5, 1, &sharedData);
	context->CSSetConstantBuffers(12, 1, &perFrame);
	context->CSSetShader(debugViewCS.get(), nullptr, 0);
	context->Dispatch((masks2Desc.Width + 7) / 8, (masks2Desc.Height + 7) / 8, 1);

	ID3D11ShaderResourceView* nullSrvs[4] = { nullptr, nullptr, nullptr, nullptr };
	ID3D11UnorderedAccessView* nullUav = nullptr;
	ID3D11Buffer* nullCbs[2] = { nullptr, nullptr };
	context->CSSetShaderResources(0, 4, nullSrvs);
	context->CSSetUnorderedAccessViews(0, 1, &nullUav, nullptr);
	context->CSSetConstantBuffers(0, 2, nullCbs);
	context->CSSetConstantBuffers(5, 1, nullCbs);
	context->CSSetConstantBuffers(12, 1, nullCbs);
	context->CSSetShader(nullptr, nullptr, 0);

	if (coverage) {
		context->CopyResource(texPreviousClaims->resource.get(), texSilhouette->resource.get());
		previousClaimsValid = true;
	}
}

void ScreenSpaceDisplacementMapping::LoadSettings(json& o_json)
{
	// Schema version the config was saved with; 0 when absent or malformed, so every migration below applies
	const uint savedVersion = o_json.contains("ReliefRuleVersion") && o_json["ReliefRuleVersion"].is_number_unsigned() ?
	                              o_json["ReliefRuleVersion"].get<uint>() :
	                              0u;

	settings = o_json;
	// Hand-edited configs may hold anything; keep the values inside the ranges the shaders expect
	if (!std::isfinite(settings.DepthScale))
		settings.DepthScale = Settings{}.DepthScale;
	if (!std::isfinite(settings.MaxDepthOffset))
		settings.MaxDepthOffset = Settings{}.MaxDepthOffset;
	settings.DepthScale = std::clamp(settings.DepthScale, kMinDepthScale, kMaxDepthScale);
	settings.MaxDepthOffset = std::clamp(settings.MaxDepthOffset, kMinMaxDepthOffset, kMaxMaxDepthOffset);

	const Settings defaults{};
	if (!std::isfinite(settings.SilhouetteScale))
		settings.SilhouetteScale = defaults.SilhouetteScale;
	if (!std::isfinite(settings.EdgeThresholdMin))
		settings.EdgeThresholdMin = defaults.EdgeThresholdMin;
	if (!std::isfinite(settings.MaxDistance))
		settings.MaxDistance = defaults.MaxDistance;
	if (!std::isfinite(settings.ReliefThreshold))
		settings.ReliefThreshold = defaults.ReliefThreshold;
	settings.ReliefThreshold = std::clamp(settings.ReliefThreshold, kMinReliefThreshold, kMaxReliefThreshold);
	settings.ReliefNeighbourhood = std::clamp(settings.ReliefNeighbourhood, kMinReliefNeighbourhood, kMaxReliefNeighbourhood);
	settings.SilhouetteScale = std::clamp(settings.SilhouetteScale, kMinSilhouetteScale, kMaxSilhouetteScale);
	settings.MaxSilhouettePixels = std::clamp(settings.MaxSilhouettePixels, kMinSilhouettePixels, kMaxSilhouettePixels);
	settings.EdgeThresholdMin = std::clamp(settings.EdgeThresholdMin, kMinEdgeThreshold, kMaxEdgeThreshold);
	settings.MaxDistance = std::clamp(settings.MaxDistance, kMinMaxDistance, kMaxMaxDistance);
	if (settings.SilhouetteTextureSource > kSilhouetteTextureEdge)
		settings.SilhouetteTextureSource = kSilhouetteTextureMirrored;

	// ReliefThreshold used to be a normalized 0-1 fraction; read as game units it would mean something
	// unrelated (0 would extend almost everything)
	if (savedVersion < kReliefThresholdUnitsVersion)
		settings.ReliefThreshold = defaults.ReliefThreshold;
	settings.ReliefRuleVersion = kReliefRuleVersion;
}

namespace
{
	/** @brief Recreates an SRV-only copy of a render target when its size or format no longer matches. */
	bool EnsureCopyOf(const RE::BSGraphics::RenderTargetData& source, eastl::unique_ptr<Texture2D>& copy, const char* name)
	{
		if (!source.texture || !source.SRV)
			return false;

		D3D11_TEXTURE2D_DESC sourceDesc;
		source.texture->GetDesc(&sourceDesc);
		if (copy && copy->desc.Width == sourceDesc.Width && copy->desc.Height == sourceDesc.Height && copy->desc.Format == sourceDesc.Format)
			return true;

		D3D11_TEXTURE2D_DESC copyDesc = sourceDesc;
		copyDesc.Usage = D3D11_USAGE_DEFAULT;
		copyDesc.BindFlags = D3D11_BIND_SHADER_RESOURCE;
		copyDesc.CPUAccessFlags = 0;
		copyDesc.MiscFlags = 0;
		D3D11_SHADER_RESOURCE_VIEW_DESC srvDesc;
		source.SRV->GetDesc(&srvDesc);
		copy = eastl::make_unique<Texture2D>(copyDesc, name);
		copy->CreateSRV(srvDesc);
		return true;
	}
}

bool ScreenSpaceDisplacementMapping::EnsureSilhouetteResources()
{
	EnsureSilhouetteDepthStates();

	auto& rts = globals::game::renderer->GetRuntimeData().renderTargets;
	const auto& main = rts[globals::deferred->forwardRenderTargets[0]];
	if (!EnsureCopyOf(main, texMainCopy, "SSDM::MainCopy") ||
		!EnsureCopyOf(rts[RE::RENDER_TARGET::kMOTION_VECTOR], texMotionVectorsCopy, "SSDM::MotionVectorsCopy") ||
		!EnsureCopyOf(rts[globals::deferred->forwardRenderTargets[2]], texNormalsCopy, "SSDM::NormalsCopy"))
		return false;

	D3D11_TEXTURE2D_DESC mainDesc;
	main.texture->GetDesc(&mainDesc);
	if (texSilhouette && texSilhouette->desc.Width == mainDesc.Width && texSilhouette->desc.Height == mainDesc.Height)
		return true;

	D3D11_TEXTURE2D_DESC claimDesc = {
		.Width = mainDesc.Width,
		.Height = mainDesc.Height,
		.MipLevels = 1,
		.ArraySize = 1,
		.Format = DXGI_FORMAT_R32_UINT,
		.SampleDesc = { 1, 0 },
		.Usage = D3D11_USAGE_DEFAULT,
		.BindFlags = D3D11_BIND_SHADER_RESOURCE | D3D11_BIND_UNORDERED_ACCESS,
		.CPUAccessFlags = 0,
		.MiscFlags = 0
	};
	texSilhouette = eastl::make_unique<Texture2D>(claimDesc, "SSDM::Silhouette");
	texSilhouette->CreateSRV({ .Format = claimDesc.Format, .ViewDimension = D3D11_SRV_DIMENSION_TEXTURE2D, .Texture2D = { .MostDetailedMip = 0, .MipLevels = 1 } });
	texSilhouette->CreateUAV({ .Format = claimDesc.Format, .ViewDimension = D3D11_UAV_DIMENSION_TEXTURE2D, .Texture2D = { .MipSlice = 0 } });

	if (!silhouetteCB)
		silhouetteCB = eastl::make_unique<ConstantBuffer>(ConstantBufferDesc<SilhouetteCB>(), "SSDM::SilhouetteCB");
	return true;
}

void ScreenSpaceDisplacementMapping::EnsureSilhouetteDepthStates()
{
	auto device = globals::d3d::device;
	if (!silhouetteDepthState) {
		// Every claimed pixel takes the claim's depth whatever was there; stencil is left untouched
		D3D11_DEPTH_STENCIL_DESC desc = {};
		desc.DepthEnable = true;
		desc.DepthWriteMask = D3D11_DEPTH_WRITE_MASK_ALL;
		desc.DepthFunc = D3D11_COMPARISON_ALWAYS;
		desc.StencilEnable = false;
		DX::ThrowIfFailed(device->CreateDepthStencilState(&desc, silhouetteDepthState.put()));
		Util::SetResourceName(silhouetteDepthState.get(), "SSDM::DepthState");
	}
	if (!silhouetteDepthBlendState) {
		D3D11_BLEND_DESC desc = {};
		desc.RenderTarget[0].BlendEnable = false;
		desc.RenderTarget[0].RenderTargetWriteMask = 0;
		DX::ThrowIfFailed(device->CreateBlendState(&desc, silhouetteDepthBlendState.put()));
		Util::SetResourceName(silhouetteDepthBlendState.get(), "SSDM::DepthBlendState");
	}
	if (!silhouetteDepthRasterizerState) {
		D3D11_RASTERIZER_DESC desc = {};
		desc.FillMode = D3D11_FILL_SOLID;
		desc.CullMode = D3D11_CULL_NONE;
		desc.DepthClipEnable = false;
		DX::ThrowIfFailed(device->CreateRasterizerState(&desc, silhouetteDepthRasterizerState.put()));
		Util::SetResourceName(silhouetteDepthRasterizerState.get(), "SSDM::DepthRasterizerState");
	}
}

void ScreenSpaceDisplacementMapping::CompileSilhouetteShaders()
{
	static constexpr const wchar_t* kDepthShader = L"Data\\Shaders\\ScreenSpaceDisplacementMapping\\silhouetteDepth.ps.hlsl";
	silhouetteScatterCS.attach(reinterpret_cast<ID3D11ComputeShader*>(
		Util::CompileShader(L"Data\\Shaders\\ScreenSpaceDisplacementMapping\\silhouetteScatter.cs.hlsl", {}, "cs_5_0")));
	silhouetteResolveCS.attach(reinterpret_cast<ID3D11ComputeShader*>(
		Util::CompileShader(L"Data\\Shaders\\ScreenSpaceDisplacementMapping\\silhouetteResolve.cs.hlsl", {}, "cs_5_0")));
	silhouetteDepthVS.attach(reinterpret_cast<ID3D11VertexShader*>(Util::CompileShader(kDepthShader, { { "VSHADER", "" } }, "vs_5_0")));
	silhouetteDepthPS.attach(reinterpret_cast<ID3D11PixelShader*>(Util::CompileShader(kDepthShader, { { "PSHADER", "" } }, "ps_5_0")));
	if (!silhouetteScatterCS || !silhouetteResolveCS || !silhouetteDepthVS || !silhouetteDepthPS) {
		silhouetteShaderFailed = true;
		silhouetteScatterCS = nullptr;
		silhouetteResolveCS = nullptr;
		silhouetteDepthVS = nullptr;
		silhouetteDepthPS = nullptr;
		logger::error("[SSDM] Failed to compile the silhouette shaders; silhouettes are disabled");
	}
}

void ScreenSpaceDisplacementMapping::DrawSilhouettes()
{
	// Masks2.z holds the region relief while the Relief channel is shown, not the contour height
	if (!IsSilhouetteActive() || IsReliefDebugActive())
		return;

	if (!silhouetteScatterCS || !silhouetteResolveCS || !silhouetteDepthVS || !silhouetteDepthPS) {
		CompileSilhouetteShaders();
		if (silhouetteShaderFailed)
			return;
	}
	if (!EnsureSilhouetteResources())
		return;

	ZoneScoped;
	TracyD3D11Zone(globals::state->tracyCtx, "SSDM - Silhouettes");

	auto renderer = globals::game::renderer;
	auto context = globals::d3d::context;
	auto& rts = renderer->GetRuntimeData().renderTargets;
	const auto& main = rts[globals::deferred->forwardRenderTargets[0]];
	const auto& normals = rts[globals::deferred->forwardRenderTargets[2]];
	const auto& motionVectors = rts[RE::RENDER_TARGET::kMOTION_VECTOR];
	const auto& masks2 = rts[MASKS2];

	silhouetteCB->Update(SilhouetteCB{
		.SilhouetteScale = settings.SilhouetteScale,
		.MaxSilhouettePixels = settings.MaxSilhouettePixels,
		.EdgeThresholdMin = settings.EdgeThresholdMin,
		.EdgeThresholdScale = kEdgeThresholdScale,
		.DepthBias = kSilhouetteDepthBias,
		.MaxDistance = settings.MaxDistance,
		.FadeRange = settings.MaxDistance * kFadeRangeFraction,
		.TextureSource = settings.SilhouetteTextureSource,
		.StackGap = kStackGap,
		.pad1 = { 0.0f, 0.0f, 0.0f } });

	const auto dispatchCount = Util::GetScreenDispatchCount(true);

	ID3D11Buffer* cbs[1] = { silhouetteCB->CB() };
	context->CSSetConstantBuffers(0, 1, cbs);
	ID3D11Buffer* sharedData = globals::state->sharedDataCB->CB();
	context->CSSetConstantBuffers(5, 1, &sharedData);
	ID3D11Buffer* perFrame = *globals::game::perFrame;
	context->CSSetConstantBuffers(12, 1, &perFrame);

	{
		TracyD3D11Zone(globals::state->tracyCtx, "SSDM - Copy");
		globals::profiler->BeginPass("SSDM::Copy");
		context->CopyResource(texMainCopy->resource.get(), main.texture);
		context->CopyResource(texMotionVectorsCopy->resource.get(), motionVectors.texture);
		context->CopyResource(texNormalsCopy->resource.get(), normals.texture);
		const UINT emptyClaim[4] = { 0xFFFFFFFFu, 0xFFFFFFFFu, 0xFFFFFFFFu, 0xFFFFFFFFu };
		context->ClearUnorderedAccessViewUint(texSilhouette->uav.get(), emptyClaim);
		globals::profiler->EndPass();
	}

	{
		TracyD3D11Zone(globals::state->tracyCtx, "SSDM - Scatter");
		ID3D11ShaderResourceView* srvs[2] = { Util::GetCurrentSceneDepthSRV(), masks2.SRV };
		ID3D11UnorderedAccessView* uavs[1] = { texSilhouette->uav.get() };
		context->CSSetShaderResources(0, 2, srvs);
		context->CSSetUnorderedAccessViews(0, 1, uavs, nullptr);
		context->CSSetShader(silhouetteScatterCS.get(), nullptr, 0);
		globals::profiler->BeginPass("SSDM::Scatter");
		context->Dispatch(dispatchCount.x, dispatchCount.y, 1);
		globals::profiler->EndPass();

		// The resolve reads the claims through an SRV, so release the UAV first
		ID3D11UnorderedAccessView* nullUav[1] = { nullptr };
		context->CSSetUnorderedAccessViews(0, 1, nullUav, nullptr);
	}

	{
		TracyD3D11Zone(globals::state->tracyCtx, "SSDM - Resolve");
		// Scene depth and Masks2 let the resolve check that the mirrored colour source lies on the column's surface
		ID3D11ShaderResourceView* srvs[6] = { texSilhouette->srv.get(), texMainCopy->srv.get(), texMotionVectorsCopy->srv.get(), texNormalsCopy->srv.get(),
			Util::GetCurrentSceneDepthSRV(), masks2.SRV };
		ID3D11UnorderedAccessView* uavs[3] = { main.UAV, motionVectors.UAV, normals.UAV };
		context->CSSetShaderResources(0, 6, srvs);
		context->CSSetUnorderedAccessViews(0, 3, uavs, nullptr);
		context->CSSetShader(silhouetteResolveCS.get(), nullptr, 0);
		globals::profiler->BeginPass("SSDM::Resolve");
		context->Dispatch(dispatchCount.x, dispatchCount.y, 1);
		globals::profiler->EndPass();
	}
	silhouettesDrawnThisFrame = true;

	ID3D11ShaderResourceView* nullSrvs[6] = { nullptr, nullptr, nullptr, nullptr, nullptr, nullptr };
	ID3D11UnorderedAccessView* nullUavs[3] = { nullptr, nullptr, nullptr };
	ID3D11Buffer* nullCbs[1] = { nullptr };
	context->CSSetShaderResources(0, 6, nullSrvs);
	context->CSSetUnorderedAccessViews(0, 3, nullUavs, nullptr);
	context->CSSetConstantBuffers(0, 1, nullCbs);
	context->CSSetConstantBuffers(5, 1, nullCbs);
	context->CSSetConstantBuffers(12, 1, nullCbs);
	context->CSSetShader(nullptr, nullptr, 0);
}

void ScreenSpaceDisplacementMapping::WriteSilhouetteDepth()
{
	if (!silhouettesDrawnThisFrame)
		return;
	silhouettesDrawnThisFrame = false;
	if (!silhouetteDepthVS || !silhouetteDepthPS || !silhouetteDepthState || !silhouetteDepthBlendState || !silhouetteDepthRasterizerState ||
		!texSilhouette || !silhouetteCB)
		return;

	auto renderer = globals::game::renderer;
	auto context = globals::d3d::context;
	auto& depthStencils = renderer->GetDepthStencilData().depthStencils;
	const auto& depth = depthStencils[RE::RENDER_TARGETS_DEPTHSTENCIL::kMAIN];
	const auto& depthCopy = depthStencils[RE::RENDER_TARGETS_DEPTHSTENCIL::kPOST_ZPREPASS_COPY];
	ID3D11ShaderResourceView* sceneDepth = Util::GetCurrentSceneDepthSRV();
	if (!depth.texture || !depth.views[0] || !depthCopy.texture || !sceneDepth)
		return;

	ZoneScoped;
	TracyD3D11Zone(globals::state->tracyCtx, "SSDM - Depth");

	// Save every piece of pipeline state this pass changes
	winrt::com_ptr<ID3D11InputLayout> oldInputLayout;
	D3D11_PRIMITIVE_TOPOLOGY oldTopology;
	winrt::com_ptr<ID3D11VertexShader> oldVS;
	winrt::com_ptr<ID3D11PixelShader> oldPS;
	ID3D11ShaderResourceView* oldSrvs[2] = {};
	ID3D11Buffer* oldCb0 = nullptr;
	ID3D11Buffer* oldCb5 = nullptr;
	ID3D11Buffer* oldCb12 = nullptr;
	winrt::com_ptr<ID3D11RasterizerState> oldRasterizer;
	UINT oldViewportCount = D3D11_VIEWPORT_AND_SCISSORRECT_OBJECT_COUNT_PER_PIPELINE;
	D3D11_VIEWPORT oldViewports[D3D11_VIEWPORT_AND_SCISSORRECT_OBJECT_COUNT_PER_PIPELINE] = {};
	ID3D11RenderTargetView* oldRtvs[D3D11_SIMULTANEOUS_RENDER_TARGET_COUNT] = {};
	winrt::com_ptr<ID3D11DepthStencilView> oldDsv;
	winrt::com_ptr<ID3D11DepthStencilState> oldDepthState;
	UINT oldStencilRef = 0;
	winrt::com_ptr<ID3D11BlendState> oldBlend;
	FLOAT oldBlendFactor[4] = {};
	UINT oldSampleMask = 0;

	context->IAGetInputLayout(oldInputLayout.put());
	context->IAGetPrimitiveTopology(&oldTopology);
	context->VSGetShader(oldVS.put(), nullptr, nullptr);
	context->PSGetShader(oldPS.put(), nullptr, nullptr);
	context->PSGetShaderResources(0, 2, oldSrvs);
	context->PSGetConstantBuffers(0, 1, &oldCb0);
	context->PSGetConstantBuffers(5, 1, &oldCb5);
	context->PSGetConstantBuffers(12, 1, &oldCb12);
	context->RSGetState(oldRasterizer.put());
	context->RSGetViewports(&oldViewportCount, oldViewports);
	context->OMGetRenderTargets(D3D11_SIMULTANEOUS_RENDER_TARGET_COUNT, oldRtvs, oldDsv.put());
	context->OMGetDepthStencilState(oldDepthState.put(), &oldStencilRef);
	context->OMGetBlendState(oldBlend.put(), oldBlendFactor, &oldSampleMask);

	D3D11_TEXTURE2D_DESC depthDesc;
	depth.texture->GetDesc(&depthDesc);
	// The whole texture: the pixel shader discards outside the dynamic-resolution render area
	const D3D11_VIEWPORT viewport = { 0.0f, 0.0f, static_cast<float>(depthDesc.Width), static_cast<float>(depthDesc.Height), 0.0f, 1.0f };

	context->IASetInputLayout(nullptr);
	context->IASetPrimitiveTopology(D3D11_PRIMITIVE_TOPOLOGY_TRIANGLELIST);
	context->VSSetShader(silhouetteDepthVS.get(), nullptr, 0);
	context->PSSetShader(silhouetteDepthPS.get(), nullptr, 0);
	// The depth copy still holds the depth the scatter saw; it is refreshed below, after the draw
	ID3D11ShaderResourceView* srvs[2] = { texSilhouette->srv.get(), sceneDepth };
	context->PSSetShaderResources(0, 2, srvs);
	ID3D11Buffer* cb0 = silhouetteCB->CB();
	ID3D11Buffer* sharedData = globals::state->sharedDataCB->CB();
	ID3D11Buffer* perFrame = *globals::game::perFrame;
	context->PSSetConstantBuffers(0, 1, &cb0);
	context->PSSetConstantBuffers(5, 1, &sharedData);
	context->PSSetConstantBuffers(12, 1, &perFrame);
	context->RSSetState(silhouetteDepthRasterizerState.get());
	context->RSSetViewports(1, &viewport);
	context->OMSetRenderTargets(0, nullptr, depth.views[0]);
	context->OMSetDepthStencilState(silhouetteDepthState.get(), 0);
	context->OMSetBlendState(silhouetteDepthBlendState.get(), nullptr, 0xFFFFFFFF);

	globals::profiler->BeginPass("SSDM::Depth");
	context->Draw(3, 0);
	globals::profiler->EndPass();

	// Unbind the depth copy and the depth target before copying one into the other
	ID3D11ShaderResourceView* nullSrvs[2] = { nullptr, nullptr };
	context->PSSetShaderResources(0, 2, nullSrvs);
	context->OMSetRenderTargets(0, nullptr, nullptr);
	context->CopyResource(depthCopy.texture, depth.texture);

	// Restore
	context->IASetInputLayout(oldInputLayout.get());
	context->IASetPrimitiveTopology(oldTopology);
	context->VSSetShader(oldVS.get(), nullptr, 0);
	context->PSSetShader(oldPS.get(), nullptr, 0);
	context->PSSetShaderResources(0, 2, oldSrvs);
	context->PSSetConstantBuffers(0, 1, &oldCb0);
	context->PSSetConstantBuffers(5, 1, &oldCb5);
	context->PSSetConstantBuffers(12, 1, &oldCb12);
	context->RSSetState(oldRasterizer.get());
	context->RSSetViewports(oldViewportCount, oldViewports);
	context->OMSetRenderTargets(D3D11_SIMULTANEOUS_RENDER_TARGET_COUNT, oldRtvs, oldDsv.get());
	context->OMSetDepthStencilState(oldDepthState.get(), oldStencilRef);
	context->OMSetBlendState(oldBlend.get(), oldBlendFactor, oldSampleMask);

	for (auto* srv : oldSrvs)
		if (srv)
			srv->Release();
	for (auto* buffer : { oldCb0, oldCb5, oldCb12 })
		if (buffer)
			buffer->Release();
	for (auto* rtv : oldRtvs)
		if (rtv)
			rtv->Release();
}

void ScreenSpaceDisplacementMapping::SaveSettings(json& o_json)
{
	o_json = settings;
}

void ScreenSpaceDisplacementMapping::RestoreDefaultSettings()
{
	settings = {};
}
