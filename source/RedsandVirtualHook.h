#pragma once

#ifndef NOMINMAX
#define NOMINMAX
#endif
#include <Windows.h>
#include <atomic>
#include <bit>

namespace RedsandAppearance
{
	enum class HookInstallResult { installed, invalidOriginal, slotChanged, protectFailed, restoreFailed };

	inline bool IsExecutable(const void* target) noexcept
	{
		MEMORY_BASIC_INFORMATION info{};
		if (!target || !::VirtualQuery(target, &info, sizeof(info)) || info.State != MEM_COMMIT || (info.Protect & PAGE_GUARD)) {
			return false;
		}
		switch (info.Protect & 0xFF) {
		case PAGE_EXECUTE:
		case PAGE_EXECUTE_READ:
		case PAGE_EXECUTE_READWRITE:
		case PAGE_EXECUTE_WRITECOPY:
			return true;
		default:
			return false;
		}
	}

	template <class Function>
	HookInstallResult InstallForwarder(void* volatile* slot, Function hook, std::atomic<Function>& original) noexcept
	{
		if (!slot || !hook) {
			return HookInstallResult::invalidOriginal;
		}
		auto* page = const_cast<void**>(slot);
		DWORD protection{};
		if (!::VirtualProtect(page, sizeof(void*), PAGE_READWRITE, &protection)) {
			return HookInstallResult::protectFailed;
		}

		auto* replacement = std::bit_cast<void*>(hook);
		auto* previous = ::InterlockedCompareExchangePointer(slot, nullptr, nullptr);
		auto result = HookInstallResult::invalidOriginal;
		if (previous != replacement && IsExecutable(previous)) {
			// The game can enter the wrapper as soon as the vtable slot changes.
			original.store(std::bit_cast<Function>(previous), std::memory_order_release);
			result = ::InterlockedCompareExchangePointer(slot, replacement, previous) == previous ?
				HookInstallResult::installed : HookInstallResult::slotChanged;
		}

		DWORD ignored{};
		return ::VirtualProtect(page, sizeof(void*), protection, &ignored) ? result : HookInstallResult::restoreFailed;
	}
}
