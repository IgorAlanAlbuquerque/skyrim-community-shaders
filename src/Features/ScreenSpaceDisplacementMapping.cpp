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
	ExtendGrazingRelief,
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

bool ScreenSpaceDisplacementMapping::IsSSGIDepthTestActive() const
{
	return loaded && globals::menu->IsOpen() && ssgiDepthTest != 0;
}

uint ScreenSpaceDisplacementMapping::GetSSGIDepthTest() const
{
	return IsSSGIDepthTestActive() ? static_cast<uint>(std::clamp(ssgiDepthTest, 0, 2)) : 0u;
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
							  "instead of the flat polygon, so joints and crevices between bricks and stones darken. It shows mostly in "
							  "shade and interiors: direct sunlight is not occluded by it."));
	}

	{
		auto _ = Util::DisableGuard(!settings.EnableSSGIDepth);

		ImGui::SliderFloat(T(TKEY("depth_scale"), "Depth Scale"), &settings.DepthScale, kMinDepthScale, kMaxDepthScale, "%.2f", ImGuiSliderFlags_AlwaysClamp);
		if (auto _tt = Util::HoverTooltipWrapper()) {
			ImGui::Text("%s", T(TKEY("depth_scale_tooltip"),
								  "How deep the relief looks to Screen Space GI, from 0 to 8. 1 matches the parallax as rendered; higher "
								  "values deepen shallow joints, up to Max Depth Offset; 0 turns the effect off."));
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
							  "an edge while the joints between them stay recessed. The extensions continue the surface's texture and are "
							  "lit, shaded and occluded at their own position like the rest of the scene. Enabling it needs a restart if "
							  "the game was started with it off."));
	}

	{
		auto _ = Util::DisableGuard(!settings.EnableSilhouettes);

		ImGui::SliderFloat(T(TKEY("silhouette_scale"), "Silhouette Strength"), &settings.SilhouetteScale, kMinSilhouetteScale, kMaxSilhouetteScale, "%.2f", ImGuiSliderFlags_AlwaysClamp);
		if (auto _tt = Util::HoverTooltipWrapper()) {
			ImGui::Text("%s", T(TKEY("silhouette_scale_tooltip"),
								  "How far stones stand out past an outline and how deep joints cut into it. 1 matches the parallax height; 0 keeps the outline straight."));
		}

		ImGui::Checkbox(T(TKEY("extend_grazing_relief"), "Extend Relief on Grazing Surfaces"), &settings.ExtendGrazingRelief);
		if (auto _tt = Util::HoverTooltipWrapper()) {
			ImGui::Text("%s", T(TKEY("extend_grazing_relief_tooltip"),
								  "On walls and floors seen along their length, parallax alone draws the stones flat. This lets each stone extend "
								  "over the surface behind it to give it volume. It changes how flat parallax surfaces look, so it is off by default."));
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
								  "Where extended relief takes its texture from. Edge, the default, repeats the edge pixel, which stays solid and sharp; "
								  "Mirrored continues the surface's own texture past the outline, reflecting it back and forth inside the part of the surface "
								  "that stays on its plane."));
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
		"Coverage: pixels silhouettes added to outlines (lit at their own position like the rest of the scene), cyan where they continue the surface's texture, blue where the texture is reflected back inside the part of the surface that stays on its plane, "
		"white where they repeat the edge pixel because Edge is selected, magenta because the surface to mirror turns away, violet because it lies outside the view, orange where a joint cuts in; "
		"striped where stones extend over their own surface farther on, drawn only with Extend Relief on Grazing Surfaces; "
		"red marks holes where the background shows between extensions, yellow pixels whose coverage changed since the last frame (with temporal AA, expected only along an extension's outer edge). "
		"Contour: on outlines, green where a stone extends, red where a joint cuts in, blue where the surface's orientation cannot be trusted (thin, curved or cut off on both sides). "
		"A skipped stone shows yellow for a sheet just behind, light grey when under half a pixel near the camera, teal when its column covers nothing; "
		"a skipped joint dark grey when under one pixel, violet with no background to show, white on a wall seen along its length, orange through a thin structure, magenta when the first pixel past the outline is not background. "
		"Relief: how far each region stands out (yellow) or sinks (blue), in game units (Visual Range = full brightness), counting its neighbours a few texels away so a stone's edge shows its centre's colour; green for stones and red for joints that pass Relief Threshold. While shown, silhouettes are paused: the relief takes the place of their contour height. "
		"SSGI Relief: the depth offset as Screen Space GI applies it at its own resolution (Depth Scale, Max Depth Offset, at the pixel each SSGI pixel shades from, repeated over the pixels it covers), coloured like Depth Offset; black while Apply to Screen Space GI is inactive."));

	ImGui::Checkbox(T(TKEY("show_depth_offset"), "Show Depth Offset"), &showDebugView);
	const char* channels[] = { T(TKEY("debug_channel_depth_offset"), "Depth Offset"), T(TKEY("debug_channel_protrusion"), "Protrusion"),
		T(TKEY("debug_channel_contour"), "Contour"), T(TKEY("debug_channel_relief"), "Relief"), T(TKEY("debug_channel_ssgi_relief"), "SSGI Relief") };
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

	ImGui::Spacing();
	const char* depthTests[] = { T(TKEY("ssgi_depth_test_off"), "Off"), T(TKEY("ssgi_depth_test_amplified"), "Amplified"),
		T(TKEY("ssgi_depth_test_pattern"), "Pattern") };
	ImGui::Combo(T(TKEY("ssgi_depth_test"), "SSGI Depth Test"), &ssgiDepthTest, depthTests, IM_ARRAYSIZE(depthTests));
	if (auto _tt = Util::HoverTooltipWrapper()) {
		ImGui::Text("%s", T(TKEY("ssgi_depth_test_tooltip"),
							  "Forces a change in Screen Space GI's working depth too large to miss, only while this menu is open; watch SSGI's texAoOutput or the image. "
							  "Pattern: a 32-pixel checkerboard of 256-unit steps on every surface. If it does not show, Screen Space GI is not running. "
							  "Amplified: the parallax offset times 64, even with Apply to Screen Space GI off. Deep dark joints mean the offset reaches Screen Space GI "
							  "and the problem is its size; no change on parallax walls while Pattern shows means the offset is missing."));
	}

	// The first reason "Apply to Screen Space GI" has no effect, in the order a user would check them
	const auto& ssgi = globals::features::screenSpaceGI;
	if (!ssgi.loaded)
		Util::Text::WrappedWarning("%s", T(TKEY("ssgi_depth_inactive_ssgi"), "Apply to Screen Space GI: inactive, Screen Space GI is not loaded."));
	else if (!globals::features::extendedMaterials.loaded)
		Util::Text::WrappedWarning("%s", T(TKEY("ssgi_depth_inactive_emat"), "Apply to Screen Space GI: inactive, Extended Materials is not loaded."));
	else if (!settings.EnableSSGIDepth)
		Util::Text::WrappedWarning("%s", T(TKEY("ssgi_depth_inactive_option"), "Apply to Screen Space GI: inactive, the option is off."));
	else if (settings.DepthScale <= 0.0f)
		Util::Text::WrappedWarning("%s", T(TKEY("ssgi_depth_inactive_scale"), "Apply to Screen Space GI: inactive, Depth Scale is 0."));
	else if (!ssgi.settings.Enabled)
		Util::Text::WrappedWarning("%s", T(TKEY("ssgi_depth_inactive_disabled"), "Apply to Screen Space GI: inactive, Screen Space GI is disabled in its settings."));
	else
		Util::Text::WrappedInfo("%s", T(TKEY("ssgi_depth_active"), "Apply to Screen Space GI: active."));

	// The count is read back a few frames late from a staging copy that DrawSilhouettes makes only while this shows
	if (IsSilhouetteActive() && !IsReliefDebugActive() && movedPixelCapacity > 0) {
		movedPixelCountWanted = true;
		ImGui::TextUnformatted(I18n::GetSingleton()->Format(TKEY("moved_pixels"),
													   { { "count", std::to_string(lastMovedPixelCount) }, { "capacity", std::to_string(movedPixelCapacity) } },
													   "Moved pixels this frame: {count} of {capacity}")
				.c_str());
		if (lastMovedPixelCount >= movedPixelCapacity)
			Util::Text::WrappedWarning("%s", T(TKEY("moved_pixels_full"), "The moved-pixel list is full: extensions past its capacity, mostly in the lower part of the screen, are dropped this frame."));
	}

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
	silhouetteGatherCS = nullptr;
	silhouetteWriteVS = nullptr;
	silhouetteWritePS = nullptr;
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
	// UI channel to shader mode. Channel 3 (relief, mode 4) reads Masks2.z, written by the material pass while
	// ReliefDebug is set, and channel 4 (SSGI relief, mode 5) Masks2.y, so neither needs silhouette bindings;
	// coverage (2) and contour (3) do. Channel 2 (contour) falls back to protrusion without this frame's
	// silhouette data.
	uint mode = static_cast<uint>(std::clamp(debugChannel, 0, 1));
	if (coverage)
		mode = 2u;
	else if (debugChannel == 2)
		mode = silhouetteData ? 3u : 1u;
	else if (debugChannel == 3)
		mode = 4u;
	else if (debugChannel == 4)
		mode = 5u;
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

	// SSGI relief mirrors what Screen Space GI's depth prefilter applies at its working resolution
	const auto& ssgi = globals::features::screenSpaceGI;
	debugViewCB->Update(DebugViewCB{ .VisualRange = debugVisualRange,
		.Mode = mode,
		.ReliefThreshold = settings.ReliefThreshold,
		.PreviousClaimsValid = previousClaimsValid ? 1u : 0u,
		.SSGIBlockShift = ssgi.loaded ? static_cast<uint>(std::clamp(ssgi.settings.ResolutionMode, 0, 2)) : 0u,
		.SSGIDepthScale = IsSSGIDepthActive() ? settings.DepthScale : 0.0f,
		.SSGIMaxDepthOffset = settings.MaxDepthOffset,
		.pad0 = 0.0f });

	// Coverage applies the gather's colour-source rule and contour the scatter's decision, so both need the
	// depth and the silhouette constants; DrawSilhouettes calls this between its scatter and its gather, so
	// silhouetteCB holds this frame's values and the depth copy and Masks2 are still the ones the scatter saw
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

	// A malformed ExtendGrazingRelief falls back to off on its own; converting it would throw, and Feature::Load
	// would then reset every SSDM setting
	json sanitized = o_json;
	if (sanitized.contains("ExtendGrazingRelief") && !sanitized["ExtendGrazingRelief"].is_boolean())
		sanitized.erase("ExtendGrazingRelief");
	settings = sanitized;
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

bool ScreenSpaceDisplacementMapping::EnsureSilhouetteResources()
{
	EnsureSilhouetteWriteStates();

	auto& rts = globals::game::renderer->GetRuntimeData().renderTargets;
	const auto& main = rts[globals::deferred->forwardRenderTargets[0]];
	if (!main.texture)
		return false;

	D3D11_TEXTURE2D_DESC mainDesc;
	main.texture->GetDesc(&mainDesc);

	if (!silhouetteCB)
		silhouetteCB = eastl::make_unique<ConstantBuffer>(ConstantBufferDesc<SilhouetteCB>(), "SSDM::SilhouetteCB");

	if (!movedPixelsDrawArgs) {
		// VertexCountPerInstance is overwritten each frame from the list's counter; one instance, no offsets
		const UINT initialArgs[4] = { 0, 1, 0, 0 };
		D3D11_SUBRESOURCE_DATA init = { .pSysMem = initialArgs };
		movedPixelsDrawArgs = eastl::make_unique<Buffer>(
			D3D11_BUFFER_DESC{ .ByteWidth = sizeof(initialArgs), .Usage = D3D11_USAGE_DEFAULT, .BindFlags = 0, .CPUAccessFlags = 0, .MiscFlags = D3D11_RESOURCE_MISC_DRAWINDIRECT_ARGS, .StructureByteStride = 0 },
			&init, "SSDM::MovedPixelsDrawArgs");
		for (auto& count : movedPixelsCount)
			count = eastl::make_unique<Buffer>(
				D3D11_BUFFER_DESC{ .ByteWidth = 16, .Usage = D3D11_USAGE_STAGING, .BindFlags = 0, .CPUAccessFlags = D3D11_CPU_ACCESS_READ, .MiscFlags = 0, .StructureByteStride = 0 },
				nullptr, "SSDM::MovedPixelsCount");
	}

	const uint capacity = static_cast<uint>((static_cast<uint64_t>(mainDesc.Width) * mainDesc.Height + kMovedPixelsPerEntryDivisor - 1) / kMovedPixelsPerEntryDivisor);
	if (!movedPixels || movedPixelCapacity != capacity) {
		movedPixels = eastl::make_unique<Buffer>(
			D3D11_BUFFER_DESC{ .ByteWidth = capacity * kMovedPixelStride, .Usage = D3D11_USAGE_DEFAULT, .BindFlags = D3D11_BIND_SHADER_RESOURCE | D3D11_BIND_UNORDERED_ACCESS, .CPUAccessFlags = 0, .MiscFlags = D3D11_RESOURCE_MISC_BUFFER_STRUCTURED, .StructureByteStride = kMovedPixelStride },
			nullptr, "SSDM::MovedPixels");
		movedPixels->CreateSRV({ .Format = DXGI_FORMAT_UNKNOWN, .ViewDimension = D3D11_SRV_DIMENSION_BUFFER, .Buffer = { .FirstElement = 0, .NumElements = capacity } });
		movedPixels->CreateUAV({ .Format = DXGI_FORMAT_UNKNOWN, .ViewDimension = D3D11_UAV_DIMENSION_BUFFER, .Buffer = { .FirstElement = 0, .NumElements = capacity, .Flags = D3D11_BUFFER_UAV_FLAG_APPEND } });
		movedPixelCapacity = capacity;
	}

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
	return true;
}

void ScreenSpaceDisplacementMapping::EnsureSilhouetteWriteStates()
{
	auto device = globals::d3d::device;
	if (!silhouetteDepthState) {
		// Every moved pixel takes its listed depth whatever was there; stencil is left untouched
		D3D11_DEPTH_STENCIL_DESC desc = {};
		desc.DepthEnable = true;
		desc.DepthWriteMask = D3D11_DEPTH_WRITE_MASK_ALL;
		desc.DepthFunc = D3D11_COMPARISON_ALWAYS;
		desc.StencilEnable = false;
		DX::ThrowIfFailed(device->CreateDepthStencilState(&desc, silhouetteDepthState.put()));
		Util::SetResourceName(silhouetteDepthState.get(), "SSDM::DepthState");
	}
	if (!silhouetteWriteBlendState) {
		// Opaque writes of every channel on all eight targets: the entry replaces the texel
		D3D11_BLEND_DESC desc = {};
		desc.IndependentBlendEnable = false;
		desc.RenderTarget[0].BlendEnable = false;
		desc.RenderTarget[0].RenderTargetWriteMask = D3D11_COLOR_WRITE_ENABLE_ALL;
		DX::ThrowIfFailed(device->CreateBlendState(&desc, silhouetteWriteBlendState.put()));
		Util::SetResourceName(silhouetteWriteBlendState.get(), "SSDM::WriteBlendState");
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
	static constexpr const wchar_t* kWriteShader = L"Data\\Shaders\\ScreenSpaceDisplacementMapping\\silhouetteWrite.hlsl";
	silhouetteScatterCS.attach(reinterpret_cast<ID3D11ComputeShader*>(
		Util::CompileShader(L"Data\\Shaders\\ScreenSpaceDisplacementMapping\\silhouetteScatter.cs.hlsl", {}, "cs_5_0")));
	silhouetteGatherCS.attach(reinterpret_cast<ID3D11ComputeShader*>(
		Util::CompileShader(L"Data\\Shaders\\ScreenSpaceDisplacementMapping\\silhouetteGather.cs.hlsl", {}, "cs_5_0")));
	silhouetteWriteVS.attach(reinterpret_cast<ID3D11VertexShader*>(Util::CompileShader(kWriteShader, {}, "vs_5_0")));
	silhouetteWritePS.attach(reinterpret_cast<ID3D11PixelShader*>(Util::CompileShader(kWriteShader, {}, "ps_5_0")));
	if (!silhouetteScatterCS || !silhouetteGatherCS || !silhouetteWriteVS || !silhouetteWritePS) {
		silhouetteShaderFailed = true;
		silhouetteScatterCS = nullptr;
		silhouetteGatherCS = nullptr;
		silhouetteWriteVS = nullptr;
		silhouetteWritePS = nullptr;
		logger::error("[SSDM] Failed to compile the silhouette shaders; silhouettes are disabled");
	}
}

void ScreenSpaceDisplacementMapping::DrawSilhouettes()
{
	// Masks2.z holds the region relief while the Relief channel is shown, not the contour height
	bool run = IsSilhouetteActive() && !IsReliefDebugActive();
	if (run && (!silhouetteScatterCS || !silhouetteGatherCS || !silhouetteWriteVS || !silhouetteWritePS)) {
		CompileSilhouetteShaders();
		run = !silhouetteShaderFailed;
	}
	if (run)
		run = EnsureSilhouetteResources();

	auto renderer = globals::game::renderer;
	auto& depthStencils = renderer->GetDepthStencilData().depthStencils;
	const auto& depth = depthStencils[RE::RENDER_TARGETS_DEPTHSTENCIL::kMAIN];
	const auto& depthCopy = depthStencils[RE::RENDER_TARGETS_DEPTHSTENCIL::kPOST_ZPREPASS_COPY];
	ID3D11ShaderResourceView* sceneDepth = Util::GetCurrentSceneDepthSRV();
	if (!depth.texture || !depth.views[0] || !depthCopy.texture || !sceneDepth)
		run = false;

	if (!run) {
		DrawDebugView();
		return;
	}

	ZoneScoped;
	TracyD3D11Zone(globals::state->tracyCtx, "SSDM - Silhouettes");

	auto context = globals::d3d::context;
	auto& rts = renderer->GetRuntimeData().renderTargets;
	const auto& main = rts[globals::deferred->forwardRenderTargets[0]];
	const auto& motionVectors = rts[RE::RENDER_TARGET::kMOTION_VECTOR];
	const auto& masks2 = rts[MASKS2];

	D3D11_TEXTURE2D_DESC depthDesc;
	depth.texture->GetDesc(&depthDesc);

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
		.MovedPixelCapacity = movedPixelCapacity,
		.WriteTargetSize = { static_cast<float>(depthDesc.Width), static_cast<float>(depthDesc.Height) },
		.GrazingRelief = settings.ExtendGrazingRelief ? 1u : 0u });

	const auto dispatchCount = Util::GetScreenDispatchCount(true);
	ID3D11Buffer* cb0 = silhouetteCB->CB();
	ID3D11Buffer* sharedData = globals::state->sharedDataCB->CB();
	ID3D11Buffer* perFrame = *globals::game::perFrame;
	ID3D11Buffer* nullCb = nullptr;
	auto bindComputeConstants = [&]() {
		context->CSSetConstantBuffers(0, 1, &cb0);
		context->CSSetConstantBuffers(5, 1, &sharedData);
		context->CSSetConstantBuffers(12, 1, &perFrame);
	};
	auto unbindComputeConstants = [&]() {
		context->CSSetConstantBuffers(0, 1, &nullCb);
		context->CSSetConstantBuffers(5, 1, &nullCb);
		context->CSSetConstantBuffers(12, 1, &nullCb);
	};

	// Pass 1: scatter relief columns into the claims
	{
		TracyD3D11Zone(globals::state->tracyCtx, "SSDM - Scatter");
		bindComputeConstants();
		ID3D11ShaderResourceView* srvs[2] = { sceneDepth, masks2.SRV };
		ID3D11UnorderedAccessView* uav = texSilhouette->uav.get();
		context->CSSetShaderResources(0, 2, srvs);
		context->CSSetUnorderedAccessViews(0, 1, &uav, nullptr);
		context->CSSetShader(silhouetteScatterCS.get(), nullptr, 0);
		globals::profiler->BeginPass("SSDM::Scatter");
		const UINT emptyClaim[4] = { 0xFFFFFFFFu, 0xFFFFFFFFu, 0xFFFFFFFFu, 0xFFFFFFFFu };
		context->ClearUnorderedAccessViewUint(texSilhouette->uav.get(), emptyClaim);
		context->Dispatch(dispatchCount.x, dispatchCount.y, 1);
		globals::profiler->EndPass();

		ID3D11ShaderResourceView* nullSrvs[2] = { nullptr, nullptr };
		ID3D11UnorderedAccessView* nullUav = nullptr;
		context->CSSetShaderResources(0, 2, nullSrvs);
		context->CSSetUnorderedAccessViews(0, 1, &nullUav, nullptr);
		context->CSSetShader(nullptr, nullptr, 0);
		unbindComputeConstants();
	}

	// The debug view reads this frame's claims with Masks2 and the depth still unmoved
	DrawDebugView();

	// Pass 2: list every claimed pixel with the values it takes; nothing is written to the G-buffer here
	{
		TracyD3D11Zone(globals::state->tracyCtx, "SSDM - Gather");
		bindComputeConstants();
		ID3D11ShaderResourceView* srvs[10] = { texSilhouette->srv.get(), sceneDepth, main.SRV, motionVectors.SRV,
			rts[NORMALROUGHNESS].SRV, rts[ALBEDO].SRV, rts[SPECULAR].SRV, rts[REFLECTANCE].SRV, rts[MASKS].SRV, masks2.SRV };
		ID3D11UnorderedAccessView* uav = movedPixels->uav.get();
		const UINT initialCount = 0;
		context->CSSetShaderResources(0, 10, srvs);
		context->CSSetUnorderedAccessViews(0, 1, &uav, &initialCount);
		context->CSSetShader(silhouetteGatherCS.get(), nullptr, 0);
		globals::profiler->BeginPass("SSDM::Gather");
		context->Dispatch(dispatchCount.x, dispatchCount.y, 1);
		globals::profiler->EndPass();

		ID3D11ShaderResourceView* nullSrvs[10] = {};
		ID3D11UnorderedAccessView* nullUav = nullptr;
		context->CSSetShaderResources(0, 10, nullSrvs);
		context->CSSetUnorderedAccessViews(0, 1, &nullUav, nullptr);
		context->CSSetShader(nullptr, nullptr, 0);
		unbindComputeConstants();

		context->CopyStructureCount(movedPixelsDrawArgs->resource.get(), 0, movedPixels->uav.get());
		// While the Debug section shows the count: copy it into one staging buffer and read the one written two
		// frames earlier without waiting; when that one is not ready yet the last value read stays
		if (std::exchange(movedPixelCountWanted, false)) {
			context->CopyStructureCount(movedPixelsCount[movedPixelCountFrame % kMovedPixelCountBuffers]->resource.get(), 0, movedPixels->uav.get());
			auto* ready = movedPixelsCount[(movedPixelCountFrame + 1) % kMovedPixelCountBuffers]->resource.get();
			D3D11_MAPPED_SUBRESOURCE mapped;
			if (SUCCEEDED(context->Map(ready, 0, D3D11_MAP_READ, D3D11_MAP_FLAG_DO_NOT_WAIT, &mapped))) {
				lastMovedPixelCount = *static_cast<const UINT*>(mapped.pData);
				context->Unmap(ready, 0);
			}
			++movedPixelCountFrame;
		}
	}

	// Pass 3: draw the list into the eight G-buffer targets and the depth
	{
		TracyD3D11Zone(globals::state->tracyCtx, "SSDM - Write");

		// Save every piece of pipeline state this pass changes
		winrt::com_ptr<ID3D11InputLayout> oldInputLayout;
		D3D11_PRIMITIVE_TOPOLOGY oldTopology;
		winrt::com_ptr<ID3D11VertexShader> oldVS;
		winrt::com_ptr<ID3D11PixelShader> oldPS;
		ID3D11ShaderResourceView* oldVsSrv = nullptr;
		ID3D11Buffer* oldVsCb0 = nullptr;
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
		context->VSGetShaderResources(0, 1, &oldVsSrv);
		context->VSGetConstantBuffers(0, 1, &oldVsCb0);
		context->RSGetState(oldRasterizer.put());
		context->RSGetViewports(&oldViewportCount, oldViewports);
		context->OMGetRenderTargets(D3D11_SIMULTANEOUS_RENDER_TARGET_COUNT, oldRtvs, oldDsv.put());
		context->OMGetDepthStencilState(oldDepthState.put(), &oldStencilRef);
		context->OMGetBlendState(oldBlend.put(), oldBlendFactor, &oldSampleMask);

		// Order must match SV_Target0-7 in silhouetteWrite.hlsl
		ID3D11RenderTargetView* rtvs[8] = { main.RTV, motionVectors.RTV, rts[NORMALROUGHNESS].RTV, rts[ALBEDO].RTV,
			rts[SPECULAR].RTV, rts[REFLECTANCE].RTV, rts[MASKS].RTV, masks2.RTV };
		// The whole texture: the gather lists only pixels inside the dynamic-resolution render area
		const D3D11_VIEWPORT viewport = { 0.0f, 0.0f, static_cast<float>(depthDesc.Width), static_cast<float>(depthDesc.Height), 0.0f, 1.0f };
		ID3D11ShaderResourceView* entries = movedPixels->srv.get();

		context->IASetInputLayout(nullptr);
		context->IASetPrimitiveTopology(D3D11_PRIMITIVE_TOPOLOGY_POINTLIST);
		context->VSSetShader(silhouetteWriteVS.get(), nullptr, 0);
		context->PSSetShader(silhouetteWritePS.get(), nullptr, 0);
		context->VSSetShaderResources(0, 1, &entries);
		context->VSSetConstantBuffers(0, 1, &cb0);
		context->RSSetState(silhouetteDepthRasterizerState.get());
		context->RSSetViewports(1, &viewport);
		context->OMSetRenderTargets(8, rtvs, depth.views[0]);
		context->OMSetDepthStencilState(silhouetteDepthState.get(), 0);
		context->OMSetBlendState(silhouetteWriteBlendState.get(), nullptr, 0xFFFFFFFF);

		globals::profiler->BeginPass("SSDM::Write");
		context->DrawInstancedIndirect(movedPixelsDrawArgs->resource.get(), 0);
		globals::profiler->EndPass();

		// Unbind the list and the targets, then refresh the depth copy every later pass reads
		ID3D11ShaderResourceView* nullSrv = nullptr;
		context->VSSetShaderResources(0, 1, &nullSrv);
		context->OMSetRenderTargets(0, nullptr, nullptr);
		context->CopyResource(depthCopy.texture, depth.texture);

		// Restore
		context->IASetInputLayout(oldInputLayout.get());
		context->IASetPrimitiveTopology(oldTopology);
		context->VSSetShader(oldVS.get(), nullptr, 0);
		context->PSSetShader(oldPS.get(), nullptr, 0);
		context->VSSetShaderResources(0, 1, &oldVsSrv);
		context->VSSetConstantBuffers(0, 1, &oldVsCb0);
		context->RSSetState(oldRasterizer.get());
		context->RSSetViewports(oldViewportCount, oldViewports);
		context->OMSetRenderTargets(D3D11_SIMULTANEOUS_RENDER_TARGET_COUNT, oldRtvs, oldDsv.get());
		context->OMSetDepthStencilState(oldDepthState.get(), oldStencilRef);
		context->OMSetBlendState(oldBlend.get(), oldBlendFactor, oldSampleMask);

		if (oldVsSrv)
			oldVsSrv->Release();
		if (oldVsCb0)
			oldVsCb0->Release();
		for (auto* rtv : oldRtvs)
			if (rtv)
				rtv->Release();
	}
}

void ScreenSpaceDisplacementMapping::SaveSettings(json& o_json)
{
	o_json = settings;
}

void ScreenSpaceDisplacementMapping::RestoreDefaultSettings()
{
	settings = {};
}
