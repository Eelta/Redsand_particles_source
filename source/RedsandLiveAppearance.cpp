#include "PCH.h"
#include "RedsandAppearancePolicy.h"
#include "RedsandLog.h"
#include "RedsandSlashRandom.h"
#include "RedsandImpactVFX.h"
#include "RedsandMaterialColor.h"
#include "RedsandUpdateScope.h"
#include "RedsandVirtualHook.h"
#include <RE/N/NiFloatExtraData.h>
#include <RE/N/NiFloatInterpolator.h>
#include <RE/N/NiFloatData.h>
#include <RE/N/NiControllerManager.h>
#include <RE/N/NiControllerSequence.h>
#include <array>
#include <algorithm>
#include <cstring>
#include <mutex>

namespace RedsandAppearance
{
	namespace
	{
		using UpdateFunction = void (*)(RE::NiNode*, RE::NiUpdateData&, std::uint32_t);
		std::atomic<UpdateFunction> downward{}, selected{}, rigid{};
		using FloatUpdate = bool (*)(RE::NiFloatInterpolator*, float, RE::NiObjectNET*, float&);
		std::atomic<FloatUpdate> floatUpdate{};
		RE::BSEffectShaderProperty* EffectShader(RE::BSGeometry* geometry)
		{
			return geometry ? netimmerse_cast<RE::BSEffectShaderProperty*>(geometry->GetGeometryRuntimeData().shaderProperty.get()) : nullptr;
		}

		std::optional<RedsandSettings::ColorTarget> ShaderGroup(const RE::BSEffectShaderProperty* shader)
		{
			const auto* name = shader ? shader->name.c_str() : nullptr;
			return name ? Group(name) : std::nullopt;
		}

		const RE::BSFixedString& RateName()
		{
			static const RE::BSFixedString name{ "RSAttackRate_v1" };
			return name;
		}

		bool UpdateFloat(RE::NiFloatInterpolator* self, float time, RE::NiObjectNET* target, float& value)
		{
			const bool result = floatUpdate.load(std::memory_order_acquire)(self, time, target, value);
			const auto* data = self->floatData.get();
			if (result && data && data->keys && data->numKeys >= 5 && data->numKeys <= 128 && data->keySize == sizeof(RE::NiFloatKey) && data->type == RE::NiFloatKey::KeyType::kLink) {
				auto* k0 = data->keys;
				auto* k1 = k0->GetKeyAt(1, data->keySize);
				auto* k2 = k0->GetKeyAt(2, data->keySize);
				if (OwnedRateCurve(k0->GetTime(), k0->GetValue(), k1->GetTime(), k1->GetValue(), k2->GetTime(), k2->GetValue())) {
					const auto* rate = target ? netimmerse_cast<RE::NiFloatExtraData*>(target->GetExtraData(RateName())) : nullptr;
					const auto config = RedsandSlashRandom::appearance ? *RedsandSlashRandom::appearance : RedsandSettings::Get();
					const auto group = ShaderGroup(EffectShader(netimmerse_cast<RE::BSGeometry*>(target)));
					value *= rate ? rate->value : RateFactor(config, group.value_or(RedsandSettings::ColorTarget::Block));
				}
			}
			return result;
		}

		bool Owned(RE::NiNode* root)
		{
			const auto* name = root ? root->name.c_str() : nullptr;
			return name && std::strcmp(name, rootTag.data()) == 0;
		}

		void StartBlockSequence(RE::NiNode* root)
		{
			static const RE::BSFixedString name{ "RSBlockSequence_v1" };
			auto* marker = netimmerse_cast<RE::NiFloatExtraData*>(root->GetExtraData(name));
			if (!marker || marker->value != 0.f) { return; }
			auto* manager = root->GetController<RE::NiControllerManager>();
			if (!manager) { return; }
			StartBlockSequenceOnce(marker->value, manager->GetSequenceByName("SpecialIdle_AreaEffect"), [](RE::NiControllerSequence* sequence) {
				return sequence->Activate(0, true, 1.f, 0.f, nullptr, false);
			});
		}

		RedsandSettings::Config ForRoot(RE::NiNode* root)
		{
			const auto base = RedsandSettings::Get();
			if (!RedsandSlashRandom::Enabled(base)) { return base; }
			static const RE::BSFixedString seedName{ "RSRandomSlashSeed_v1" };
			RedsandImpactVFX::BindRandomSlashRoot(root);
			auto* seed = netimmerse_cast<RE::NiFloatExtraData*>(root->GetExtraData(seedName));
			if (!seed) {



				static const RE::BSFixedString cutName{ lengthTag.data() };
				if (!root->GetObjectByName(cutName)) { return base; }
				const auto value = RedsandSlashRandom::attackSeed ? RedsandSlashRandom::attackSeed : RedsandSlashRandom::NextSeed();
				RE::NiPointer<RE::NiFloatExtraData> extra{ RE::NiFloatExtraData::Create(seedName, static_cast<float>(value)) };
				if (!extra || !root->AddExtraData(extra.get())) { return base; }
				seed = extra.get();
			}
			const auto value = RedsandSlashRandom::ReadSceneSeed(seed->value);
			return value ? RedsandSlashRandom::Sample(base, value->value, value->contact) : base;
		}

		std::optional<RedsandSettings::ColorTarget> Tint(RE::BSGeometry* geometry, const RedsandSettings::Config& config);
		void Scale(RE::NiNode* root, const RedsandSettings::Config& config)
		{
			if (!Owned(root)) { return; }
			static const RE::BSFixedString name{ "RSScale_v2" };
			auto* marker = netimmerse_cast<RE::NiFloatExtraData*>(root->GetExtraData(name));
			if (!marker) {
				RE::NiPointer<RE::NiFloatExtraData> extra{ RE::NiFloatExtraData::Create(name, root->local.scale) };
				if (!extra || !root->AddExtraData(extra.get())) { return; }
				marker = extra.get();
			}
			bool isHit = false;
			std::array<RE::NiAVObject*, 128> pending{}, visited{};
			unsigned count = 1, done = 0;
			pending[0] = root;
			while (count && done < visited.size()) {
				auto* object = pending[--count];
				if (!object || std::find(visited.begin(), visited.begin() + done, object) != visited.begin() + done) { continue; }
				visited[done++] = object;
				if (auto* node = object->AsNode()) {
					for (const auto& child : node->children) { if (child && count < pending.size()) { pending[count++] = child.get(); } }
				}
				if (auto* geometry = netimmerse_cast<RE::BSGeometry*>(object)) {
					isHit |= Tint(geometry, config) == RedsandSettings::ColorTarget::Hit;
				}
			}
			root->local.scale = marker->value * (isHit ? config.hitSize : config.impactSize);
		}

		std::optional<RedsandSettings::ColorTarget> Tint(RE::BSGeometry* geometry, const RedsandSettings::Config& config)
		{
			auto* shader = EffectShader(geometry);
			const auto group = ShaderGroup(shader);
			if (!group) { return {}; }

			auto* rate = netimmerse_cast<RE::NiFloatExtraData*>(geometry->GetExtraData(RateName()));
			if (rate || config.slashRandomValues) {
				const auto factor = RateFactor(config, *group);
				if (rate) { rate->value = factor; }
				else {
					RE::NiPointer<RE::NiFloatExtraData> extra{ RE::NiFloatExtraData::Create(RateName(), factor) };
					if (extra) { geometry->AddExtraData(extra.get()); }
				}
			}
			auto* material = shader->GetMaterial();
			if (!material) { return group; }
			static const RE::BSFixedString markerName{ "RSRGBPeak_v1" };
			auto* marker = netimmerse_cast<RE::NiFloatExtraData*>(geometry->GetExtraData(markerName));
			if (!marker) {
				const auto peak = std::max({ material->baseColor.red, material->baseColor.green, material->baseColor.blue, 0.f });
				RE::NiPointer<RE::NiFloatExtraData> owned{ RE::NiFloatExtraData::Create(markerName, -std::max(peak, .0001f)) };
				if (!owned || !geometry->AddExtraData(owned.get())) { return group; }
				marker = owned.get();
			}
			const auto& rgb = Color(config, *group);
			const float peak = std::abs(marker->value);
			std::optional<float> wantedGlow;
			static const RE::BSFixedString glowName{ "RSGlow_v2" }, animatedName{ "RSAnimatedGlow_v2" }, originalGlowName{ "RSOriginalGlow_v1" };
			if (!shader->GetExtraData(animatedName)) {
				auto* glow = netimmerse_cast<RE::NiFloatExtraData*>(geometry->GetExtraData(glowName));
				if (!glow) {
					RE::NiPointer<RE::NiFloatExtraData> extra{ RE::NiFloatExtraData::Create(glowName, material->baseColorScale) };
					if (extra && geometry->AddExtraData(extra.get())) { glow = extra.get(); }
				}
				if (glow) { wantedGlow = GlowStrength(glow->value, shader->GetExtraData(originalGlowName) != nullptr, config, *group); }
			}
			if (!RedsandMaterialColor::Commit(shader, material, { rgb[0] * peak, rgb[1] * peak, rgb[2] * peak },
				wantedGlow, marker->value < 0.f, [](auto* copy) { copy->~BSEffectShaderMaterial(); RE::free(copy); })) { return group; }
			marker->value = peak;
			static std::array<std::atomic<unsigned>, static_cast<unsigned>(RedsandSettings::ColorTarget::Count)> appliedLogs{};
			auto& groupLogs = appliedLogs[static_cast<unsigned>(*group)];
			if (groupLogs.load(std::memory_order_relaxed) < 6 && groupLogs.fetch_add(1, std::memory_order_relaxed) < 6) {
				logger::info("Redsand rendered owned VFX: node={} group={} rgb={}/{}/{} glow={} alpha={} scale={}",
					geometry->name.c_str(), static_cast<unsigned>(*group), material->baseColor.red, material->baseColor.green,
					material->baseColor.blue, material->baseColorScale, material->baseColor.alpha, geometry->world.scale);
			}
			return group;
		}

		void Apply(RE::NiNode* root, const RedsandSettings::Config& config)
		{
			if (!Owned(root)) { return; }


			std::array<RE::NiAVObject*, 128> pending{}, visited{};
			unsigned count = 1, done = 0;
			pending[0] = root;
			while (count && done < visited.size()) {
				auto* object = pending[--count];
				if (!object || std::find(visited.begin(), visited.begin() + done, object) != visited.begin() + done) { continue; }
				visited[done++] = object;
				if (auto* node = object->AsNode()) {
					const auto* nodeName = node->name.c_str();
					if (nodeName && std::strcmp(nodeName, lengthTag.data()) == 0) {


						node->local.rotate = RE::NiMatrix3{};
						node->local.rotate.entry[0][0] = config.cutLength * RedsandSettings::cutLengthBaseline;
						node->local.rotate.entry[1][1] = config.cutWidth;
						node->local.rotate.entry[2][2] = config.cutWidth;
					}
					for (const auto& child : node->children) { if (child && count < pending.size()) { pending[count++] = child.get(); } }
				}
				if (auto* geometry = netimmerse_cast<RE::BSGeometry*>(object)) { Tint(geometry, config); }
			}
		}
		void UpdateOwned(UpdateFunction original, RE::NiNode* root, RE::NiUpdateData& data, std::uint32_t arg)
		{
			if (!Owned(root)) { original(root, data, arg); return; }
            UpdateScope scope(root);
            if (scope.Nested()) { original(root, data, arg); return; }
			StartBlockSequence(root);
			const auto config = ForRoot(root);
			RedsandSlashRandom::AppearanceScope appearance(config);



			Scale(root, config);
			original(root, data, arg);
			Apply(root, config);
		}
		void Downward(RE::NiNode* root, RE::NiUpdateData& data, std::uint32_t arg) { UpdateOwned(downward.load(std::memory_order_acquire), root, data, arg); }
		void Selected(RE::NiNode* root, RE::NiUpdateData& data, std::uint32_t arg) { UpdateOwned(selected.load(std::memory_order_acquire), root, data, arg); }
		void Rigid(RE::NiNode* root, RE::NiUpdateData& data, std::uint32_t arg) { UpdateOwned(rigid.load(std::memory_order_acquire), root, data, arg); }
	}
	void Install()
	{
		static std::once_flag once;
		std::call_once(once, [] {
			const REL::Relocation<void**> nodes{ RE::VTABLE_NiNode[0] };
			const REL::Relocation<void**> floats{ RE::VTABLE_NiFloatInterpolator[0] };
			const auto install = [](const char* name, void** slot, auto hook, auto& original) {
				const auto result = InstallForwarder(slot, hook, original);
				if (result != HookInstallResult::installed) {
					logger::warn("Redsand scene hook {} installation status {}", name, static_cast<int>(result));
				}
				return result == HookInstallResult::installed ? 1 : 0;
			};
			int installed = install("NiNode downward", nodes.get() + 0x2C, Downward, downward);
			installed += install("NiNode selected", nodes.get() + 0x2D, Selected, selected);
			installed += install("NiNode rigid", nodes.get() + 0x2E, Rigid, rigid);
			installed += install("NiFloatInterpolator update", floats.get() + 0x29, UpdateFloat, floatUpdate);
			logger::info("Redsand continuous VFX controls installed: brightness=0..20 density=0..10 size=.05..10; tagged curve outputs only; hooks={}/4", installed);
		});
	}
}
