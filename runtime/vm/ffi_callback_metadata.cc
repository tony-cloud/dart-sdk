// Copyright (c) 2023, the Dart project authors.  Please see the AUTHORS file
// for details. All rights reserved. Use of this source code is governed by a
// BSD-style license that can be found in the LICENSE file.

#include "vm/ffi_callback_metadata.h"

#if defined(DART_HOST_OS_FUCHSIA)
#include <fuchsia/io/cpp/fidl.h>
#include <fuchsia/kernel/cpp/fidl.h>
#include <lib/fdio/directory.h>
#include <lib/fdio/io.h>
#include <zircon/status.h>
#include <zircon/syscalls.h>
#endif

#include "vm/allocation.h"
#include "vm/compiler/assembler/disassembler.h"
#include "vm/dart_api_state.h"
#include "vm/exceptions.h"
#include "vm/ffi/callback_function.h"
#include "vm/ffi/interpreter_callback.h"
#include "vm/flag_list.h"
#include "vm/object.h"
#include "vm/port.h"
#include "vm/runtime_entry.h"
#include "vm/stub_code.h"
#include "vm/zone_text_buffer.h"

namespace dart {

#if defined(HOST_ARCH_ARM64) && defined(SIMULATOR_FFI)
extern "C" void SimulatorFfiCallbackTrampoline();
extern "C" void SimulatorFfiCallbackTrampolineEnd();

// Constants used in ffi_trampolines_arm64.S that can't be checked there, so
// update SimulatorFfiCallbackTrampoline in that file if any assert below fails.
COMPILE_ASSERT(sizeof(CallbackContext) == 144);
COMPILE_ASSERT(FfiCallbackMetadata::kDoRedirectedFfiCallback == 1);
#if defined(DART_TARGET_OS_FUCHSIA)
COMPILE_ASSERT(FfiCallbackMetadata::kPageSize == 4 * KB);
COMPILE_ASSERT(FfiCallbackMetadata::NumCallbackTrampolinesPerPage() == 473);
#elif defined(DART_TARGET_OS_MACOS)
COMPILE_ASSERT(FfiCallbackMetadata::kPageSize == 16 * KB);
COMPILE_ASSERT(FfiCallbackMetadata::NumCallbackTrampolinesPerPage() == 2009);
#else
COMPILE_ASSERT(FfiCallbackMetadata::kPageSize == 64 * KB);
COMPILE_ASSERT(FfiCallbackMetadata::NumCallbackTrampolinesPerPage() == 8153);
#endif
#endif  // defined(HOST_ARCH_ARM64) && defined(SIMULATOR_FFI)

FfiCallbackMetadata::FfiCallbackMetadata() {
#if defined(HOST_ARCH_ARM64) && defined(SIMULATOR_FFI)
  // Additional asserts for SimulatorFfiCallbackTrampoline
  // in ffi_trampoline_arm64.S that can't be done at compile time.
  ASSERT_EQUAL(OFFSET_OF(CallbackContext, integer_arguments), 0);
  ASSERT_EQUAL(OFFSET_OF(CallbackContext, double_arguments), 64);
  ASSERT_EQUAL(OFFSET_OF(CallbackContext, return_struct_pointer), 128);
  ASSERT_EQUAL(OFFSET_OF(CallbackContext, sp), 136);
#endif
}

void FfiCallbackMetadata::EnsureStubPageLocked() {
  ASSERT(lock_.IsOwnedByCurrentThread());

#if defined(DART_HOST_OS_FUCHSIA)
  if (rx_vmo_ == ZX_HANDLE_INVALID) {
    int fd = -1;
    const char* path = "pkg/lib/ffi_callback_stub.bin";
    zx_status_t status =
        fdio_open3_fd(path,
                      static_cast<uint64_t>(fuchsia::io::PERM_READABLE |
                                            fuchsia::io::PERM_EXECUTABLE),
                      &fd);
    if (status != ZX_OK) {
      FATAL("fdio_open3_fd(%s) failed: %s\n", path,
            zx_status_get_string(status));
    }
    status = fdio_get_vmo_exec(fd, &rx_vmo_);
    if (status != ZX_OK) {
      FATAL("fdio_get_vmo_exec failed %s\n", zx_status_get_string(status));
    }
    offset_of_first_trampoline_in_page_ =
        FfiCallbackMetadata::kUbsanTargetValidationPaddingSize;
  }
  return;
#endif

  if (stub_page_ != nullptr) {
    return;
  }

  ASSERT_LESS_OR_EQUAL(VirtualMemory::PageSize(), kPageSize);

  // Both compiled code and interpreted code use the same first-level
  // trampoline.
  const Code& trampoline_code = StubCode::FfiCallbackTrampoline();
  uword code_start = trampoline_code.EntryPoint();
  uword code_end = code_start + trampoline_code.Size();
#if defined(HOST_ARCH_ARM64) && defined(SIMULATOR_FFI)
  if (FLAG_use_simulator) {
    // Use the simulator's first-level trampoline instead, which
    // calls DoRedirectedFfiCallback ->
    // Simulator::DoRedirectedFfiTrampoline, which handles both
    // compiled and interpreted callbacks.
    code_start = reinterpret_cast<uword>(SimulatorFfiCallbackTrampoline);
    code_end = reinterpret_cast<uword>(SimulatorFfiCallbackTrampolineEnd);
  }
#endif
  ASSERT(code_start > 0);
  ASSERT(code_end > code_start);
  uword code_size = code_end - code_start;
  const uword page_start = code_start & ~(VirtualMemory::PageSize() - 1);
  ASSERT_LESS_OR_EQUAL((code_start - page_start) + code_size, RXMappingSize());

  // Stub page uses a tight (unaligned) bound for the end of the code area.
  // Otherwise we can read past the end of the code area when doing DuplicateRX.
  stub_page_ = VirtualMemory::ForImagePage(reinterpret_cast<void*>(page_start),
                                           code_end - page_start);

  offset_of_first_trampoline_in_page_ =
      code_start - page_start +
      FfiCallbackMetadata::kUbsanTargetValidationPaddingSize;
}

FfiCallbackMetadata::~FfiCallbackMetadata() {
  // Unmap all the trampoline pages. 'VirtualMemory's are new-allocated.
  delete stub_page_;
  for (intptr_t i = 0; i < trampoline_pages_.length(); ++i) {
    delete trampoline_pages_[i];
  }
#if defined(DART_HOST_OS_FUCHSIA)
  zx_handle_close(rx_vmo_);
#endif
}

namespace {
uword RXAreaStart(VirtualMemory* page) {
  return page->start() + page->OffsetToExecutableAlias();
}
}  // namespace

void FfiCallbackMetadata::FillRuntimeFunction(VirtualMemory* page,
                                              uword index,
                                              void* function) {
  void** slot = reinterpret_cast<void**>(RXAreaStart(page) +
                                         RuntimeFunctionOffset(index));
  *slot = function;
}

FfiCallbackMetadata* FfiCallbackMetadata::Instance(Trampoline trampoline) {
  const uword start = MappingStart(trampoline);
  return *reinterpret_cast<FfiCallbackMetadata**>(
      start + RuntimeFunctionOffset(kGroupFfiCallbackMetadata));
}

VirtualMemory* FfiCallbackMetadata::AllocateTrampolinePage() {
#if defined(DART_HOST_OS_FUCHSIA)
  zx_handle_t vmar = ZX_HANDLE_INVALID;
  zx_vaddr_t addr = 0;
  zx_vm_option_t align_flag = Utils::ShiftForPowerOfTwo(MappingAlignment())
                              << ZX_VM_ALIGN_BASE;
  ASSERT((ZX_VM_ALIGN_1KB <= align_flag) && (align_flag <= ZX_VM_ALIGN_4GB));
  zx_status_t status = zx_vmar_allocate(
      zx_vmar_root_self(),
      ZX_VM_CAN_MAP_SPECIFIC | ZX_VM_CAN_MAP_READ | ZX_VM_CAN_MAP_WRITE |
          ZX_VM_CAN_MAP_EXECUTE | align_flag,
      0, MappingSize(), &vmar, &addr);
  if (status != ZX_OK) {
    FATAL("zx_vmar_allocate failed: %s", zx_status_get_string(status));
  }

  zx_handle_t rw_vmo = ZX_HANDLE_INVALID;
  status = zx_vmo_create(RWMappingSize(), 0, &rw_vmo);
  if (status != ZX_OK) {
    FATAL("zx_vmo_create failed: %s", zx_status_get_string(status));
  }
  const char* name = "dart-ffi-callback-bss";
  zx_object_set_property(rw_vmo, ZX_PROP_NAME, name, strlen(name));

  zx_vaddr_t rx_addr = 0;
  status =
      zx_vmar_map(vmar, ZX_VM_SPECIFIC | ZX_VM_PERM_READ | ZX_VM_PERM_EXECUTE,
                  /*vmar_offset=*/0, rx_vmo_,
                  /*vmo_offset=*/0, RXMappingSize(), &rx_addr);
  if (status != ZX_OK) {
    FATAL("zx_vmar_map failed: %s", zx_status_get_string(status));
  }

  zx_vaddr_t rw_addr = 0;
  status =
      zx_vmar_map(vmar, ZX_VM_SPECIFIC | ZX_VM_PERM_READ | ZX_VM_PERM_WRITE,
                  /*vmar_offset=*/RXMappingSize(), rw_vmo,
                  /*vmo_offset=*/0, RWMappingSize(), &rw_addr);
  if (status != ZX_OK) {
    FATAL("zx_vmar_map failed: %s", zx_status_get_string(status));
  }

  zx_handle_close(rw_vmo);
  zx_handle_close(vmar);
  return VirtualMemory::Adopt(reinterpret_cast<void*>(addr), MappingSize());
#endif

#if defined(DART_HOST_OS_MACOS) && defined(DART_PRECOMPILED_RUNTIME)
  const bool should_remap_stub_page = true;
#else
  const bool should_remap_stub_page = false;  // No support for remapping.
#endif

#if defined(DART_HOST_OS_MACOS)
  // If we are not going to use vm_remap then we need to pass
  // is_executable=true so that pages get allocated with MAP_JIT flag or
  // using RX workarounds if necessary. Otherwise OS will kill us with a
  // codesigning violation if hardened runtime is enabled or we will simply
  // not be able to execute trampoline code.
  const bool is_executable = !should_remap_stub_page;
#else
  // On other operating systems we can simply flip RW->RX as necessary.
  const bool is_executable = false;
#endif

  VirtualMemory* new_page = VirtualMemory::AllocateAligned(
      MappingSize(), MappingAlignment(), is_executable,
      "FfiCallbackMetadata::TrampolinePage");
  if (new_page == nullptr) {
    return nullptr;
  }

  if (should_remap_stub_page) {
#if defined(DART_HOST_OS_MACOS)
    if (!stub_page_->DuplicateRX(new_page)) {
      delete new_page;
      return nullptr;
    }
#else
    static_assert(!should_remap_stub_page,
                  "Remaping only supported on Mac OS X");
#endif
  } else {
    // If we are creating executable mapping then simply fill it with code by
    // copying the page.
    const intptr_t aligned_size =
        Utils::RoundUp(stub_page_->size(), VirtualMemory::PageSize());
    ASSERT(new_page->start() >= stub_page_->end() ||
           new_page->end() <= stub_page_->start());
    memcpy(new_page->address(), stub_page_->address(),  // NOLINT
           stub_page_->size());

    VirtualMemory::WriteProtectCode(new_page->address(), aligned_size);
    if (VirtualMemory::ShouldDualMapExecutablePages()) {
      ASSERT(new_page->OffsetToExecutableAlias() != 0);
      VirtualMemory::Protect(
          reinterpret_cast<void*>(RXAreaStart(new_page) + RXMappingSize()),
          RWMappingSize(), VirtualMemory::kReadWrite);
    }
  }

#if !defined(PRODUCT) || defined(FORCE_INCLUDE_DISASSEMBLER)
  if (FLAG_support_disassembler && FLAG_disassemble_stubs) {
    DisassembleToStdout formatter;
    THR_Print("Code for duplicated stub 'FfiCallbackTrampoline' {\n");
    const uword code_start =
        RXAreaStart(new_page) + offset_of_first_trampoline_in_page_;
    Disassembler::Disassemble(code_start, code_start + kPageSize, &formatter,
                              /*comments=*/nullptr);
    THR_Print("}\n");
  }
#endif

  return new_page;
}

void FfiCallbackMetadata::EnsureFreeListNotEmptyLocked() {
  ASSERT(lock_.IsOwnedByCurrentThread());
  EnsureStubPageLocked();

  if (free_list_head_ != nullptr) {
    return;
  }

  VirtualMemory* new_page = AllocateTrampolinePage();
  if (new_page == nullptr) {
    Exceptions::ThrowOOM();
  }
  trampoline_pages_.Add(new_page);

  // Fill in the runtime functions.
  FillRuntimeFunction(new_page, kGetFfiCallbackMetadata,
                      reinterpret_cast<void*>(DLRT_GetFfiCallbackMetadata));
#if defined(SIMULATOR_FFI) && defined(HOST_ARCH_ARM64)
  FillRuntimeFunction(new_page, kDoRedirectedFfiCallback,
                      reinterpret_cast<void*>(DoRedirectedFfiCallback));
#endif
  FillRuntimeFunction(new_page, kGroupFfiCallbackMetadata, this);

  // Add all the trampolines to the free list.
  const intptr_t trampolines_per_page = NumCallbackTrampolinesPerPage();
  MetadataEntry* metadata_entry = reinterpret_cast<MetadataEntry*>(
      RXAreaStart(new_page) + MetadataOffset());
  for (intptr_t i = 0; i < trampolines_per_page; ++i) {
    AddToFreeListLocked(&metadata_entry[i]);
  }
}

FfiCallbackMetadata::Trampoline FfiCallbackMetadata::CreateMetadataEntry(
    Isolate* target_isolate,
    IsolateGroup* target_isolate_group,
    TrampolineType trampoline_type,
    uword target_entry_point,
    PersistentHandle* function_handle,
    uint64_t context,
    MetadataEntry** list_head) {
  MutexLocker locker(&lock_);
  EnsureFreeListNotEmptyLocked();
  ASSERT(free_list_head_ != nullptr);
  MetadataEntry* entry = free_list_head_;
  free_list_head_ = entry->free_list_next_;
  if (free_list_head_ == nullptr) {
    ASSERT(free_list_tail_ == entry);
    free_list_tail_ = nullptr;
  }
  MetadataEntry* next_entry = *list_head;
  if (next_entry != nullptr) {
    ASSERT(next_entry->list_prev_ == nullptr);
    next_entry->list_prev_ = entry;
  }
  if (target_isolate != nullptr) {
    *entry = MetadataEntry(target_isolate, trampoline_type, target_entry_point,
                           function_handle, context, nullptr, next_entry);
  } else {
    ASSERT(target_isolate_group != nullptr);
    *entry =
        MetadataEntry(target_isolate_group, trampoline_type, target_entry_point,
                      function_handle, context, nullptr, next_entry);
  }
  *list_head = entry;
  return TrampolineOfMetadataEntry(entry);
}

void FfiCallbackMetadata::AddToFreeListLocked(MetadataEntry* entry) {
  ASSERT(lock_.IsOwnedByCurrentThread());
  if (free_list_tail_ == nullptr) {
    ASSERT(free_list_head_ == nullptr);
    free_list_head_ = free_list_tail_ = entry;
  } else {
    ASSERT(free_list_head_ != nullptr && free_list_tail_ != nullptr);
    ASSERT(!free_list_tail_->metadata()->IsLive());
    free_list_tail_->free_list_next_ = entry;
    free_list_tail_ = entry;
  }
  entry->metadata()->context_ = 0;
  entry->metadata()->function_handle_ = nullptr;
  entry->metadata()->target_isolate_ = nullptr;
  entry->free_list_next_ = nullptr;
}

void FfiCallbackMetadata::DeleteCallbackLocked(MetadataEntry* entry) {
  ASSERT(lock_.IsOwnedByCurrentThread());
  if (auto* const handle = entry->metadata()->function_handle()) {
    entry->metadata()->api_state()->FreePersistentHandle(handle);
  }
  if ((entry->metadata()->trampoline_type_ != TrampolineType::kAsync ||
       IsInterpreterFfiCallbackEntry(entry->metadata()->target_entry_point_)) &&
      entry->metadata()->context_ != 0) {
    ASSERT(entry->metadata()->target_isolate_ != nullptr);
    entry->metadata()->api_state()->FreePersistentHandle(
        entry->metadata()->context_handle());
  }
  AddToFreeListLocked(entry);
}

void FfiCallbackMetadata::DeleteAllCallbacks(MetadataEntry** list_head) {
  MutexLocker locker(&lock_);
  for (MetadataEntry* entry = *list_head; entry != nullptr;) {
    MetadataEntry* next = entry->list_next();
    DeleteCallbackLocked(entry);
    entry = next;
  }
  *list_head = nullptr;
}

void FfiCallbackMetadata::DeleteCallback(Trampoline trampoline,
                                         MetadataEntry** list_head) {
  MutexLocker locker(&lock_);
  auto* entry = MetadataEntryOfTrampoline(trampoline);
  ASSERT(entry->metadata()->IsLive());
  auto* prev = entry->list_prev_;
  auto* next = entry->list_next_;
  if (prev != nullptr) {
    prev->list_next_ = next;
  } else {
    ASSERT(*list_head == entry);
    *list_head = next;
  }
  if (next != nullptr) {
    next->list_prev_ = prev;
  }
  DeleteCallbackLocked(entry);
}

bool FfiCallbackMetadata::IsInterpretedTrampolineEntryPoint(uword entry_point) {
#if defined(DART_DYNAMIC_MODULES) && defined(HOST_ARCH_ARM64)
  return entry_point ==
         StubCode::InterpretedFfiCallbackTrampoline().EntryPoint();
#else
  return false;
#endif
}

uword FfiCallbackMetadata::GetEntryPoint(Zone* zone, const Function& function) {
#if defined(DART_DYNAMIC_MODULES) && defined(HOST_ARCH_ARM64)
  // If the FFI callback trampoline has already been compiled, then defer to it.
  if (!function.HasCode() && function.FfiCallbackTarget() != Function::null() &&
      Function::Handle(zone, function.FfiCallbackTarget()).IsInterpreted()) {
    return StubCode::InterpretedFfiCallbackTrampoline().EntryPoint();
  }
#endif
  const auto& code =
      Code::Handle(zone, FLAG_precompiled_mode ? function.CurrentCode()
                                               : function.EnsureHasCode());
  ASSERT(!code.IsNull());
  return code.EntryPoint();
}

PersistentHandle* FfiCallbackMetadata::CreatePersistentHandle(
    IsolateGroup* isolate_group,
    const Object& obj) {
  ASSERT(isolate_group != nullptr);
  auto* api_state = isolate_group->api_state();
  ASSERT(api_state != nullptr);
  auto* handle = api_state->AllocatePersistentHandle();
  handle->set_ptr(obj);
  return handle;
}

namespace {

// Callback page allocation can throw through a VM longjmp. Keep the persistent
// descriptor root owned by a StackResource until metadata publication succeeds.
class CallbackContextRollback : public StackResource {
 public:
  CallbackContextRollback(Thread* thread,
                          ApiState* state,
                          const Array& descriptor)
      : StackResource(thread), state_(state) {
    handle_ = state_->AllocatePersistentHandle();
    handle_->set_ptr(descriptor);
  }

  ~CallbackContextRollback() {
    if (handle_ != nullptr) state_->FreePersistentHandle(handle_);
  }

  PersistentHandle* handle() const { return handle_; }
  void Release() { handle_ = nullptr; }

 private:
  ApiState* const state_;
  PersistentHandle* handle_ = nullptr;
};

ArrayPtr NewInterpreterCallbackDescriptor(Zone* zone,
                                          const Function& function,
                                          const Closure& closure,
                                          Dart_Port send_port = ILLEGAL_PORT) {
  const auto kind = function.GetFfiCallbackKind();
  bool valid = false;
  switch (kind) {
    case FfiCallbackKind::kIsolateLocalStaticCallback:
    case FfiCallbackKind::kIsolateGroupBoundStaticCallback:
      valid = closure.IsNull() &&
              function.FfiCallbackTarget() != Function::null() &&
              send_port == ILLEGAL_PORT;
      break;
    case FfiCallbackKind::kIsolateLocalClosureCallback:
    case FfiCallbackKind::kIsolateGroupBoundClosureCallback:
      valid = !closure.IsNull() &&
              function.FfiCallbackTarget() == Function::null() &&
              send_port == ILLEGAL_PORT;
      break;
    case FfiCallbackKind::kAsyncCallback:
      valid = closure.IsNull() &&
              function.FfiCallbackTarget() == Function::null() &&
              send_port > ILLEGAL_PORT &&
              PortMap::GetOriginId(send_port) ==
                  Thread::Current()->isolate_group()->id();
      break;
    default:
      break;
  }
  if (!valid) {
    Exceptions::ThrowArgumentError(String::Handle(
        zone, String::New("Callback kind does not match its target, closure "
                          "or receive port.")));
  }

  InterpreterFfiCallbackFallback fallback;
  const char* error = nullptr;
  const auto preparation =
      PrepareInterpreterFfiCallback(zone, function, &fallback, &error);
  switch (preparation) {
    case InterpreterFfiCallbackPreparation::kReady:
      break;
    case InterpreterFfiCallbackPreparation::kInvalidSignature:
      Exceptions::ThrowArgumentError(String::Handle(zone, String::New(error)));
    case InterpreterFfiCallbackPreparation::kUnsupportedKind:
    case InterpreterFfiCallbackPreparation::kUnsupportedSignature:
      Exceptions::ThrowUnsupportedError(error);
  }

  const auto& descriptor = Array::Handle(
      zone, Array::New(kInterpreterFfiCallbackDescriptorLength, Heap::kOld));
  const auto& encoded_fallback = TypedData::Handle(
      zone,
      TypedData::New(kTypedDataUint8ArrayCid, sizeof(fallback), Heap::kOld));
  {
    NoSafepointScope no_safepoint;
    memcpy(encoded_fallback.DataAddr(0), &fallback, sizeof(fallback));
  }
  descriptor.SetAt(kInterpreterFfiCallbackFunction, function);
  descriptor.SetAt(kInterpreterFfiCallbackClosure, closure);
  descriptor.SetAt(kInterpreterFfiCallbackSendPort,
                   Integer::Handle(zone, Integer::New(send_port)));
  descriptor.SetAt(kInterpreterFfiCallbackFallback, encoded_fallback);
  return descriptor.ptr();
}

}  // namespace

FfiCallbackMetadata::Trampoline FfiCallbackMetadata::CreateLocalFfiCallback(
    Isolate* isolate,
    IsolateGroup* isolate_group,
    Zone* zone,
    const Function& function,
    const Closure& closure,
    MetadataEntry** list_head) {
  if (IsRuntimeFfiCallbackFunction(function)) {
    if (!InterpreterFfiCallbacksSupported()) {
      Exceptions::ThrowUnsupportedError(
          "Interpreted FFI callbacks require native ARM64 Shorebird AOT.");
    }
    const auto kind = function.GetFfiCallbackKind();
    const bool is_local =
        kind == FfiCallbackKind::kIsolateLocalStaticCallback ||
        kind == FfiCallbackKind::kIsolateLocalClosureCallback;
    const bool is_group =
        kind == FfiCallbackKind::kIsolateGroupBoundStaticCallback ||
        kind == FfiCallbackKind::kIsolateGroupBoundClosureCallback;
    if (!((is_local && isolate != nullptr && isolate_group == nullptr) ||
          (is_group && isolate == nullptr && isolate_group != nullptr))) {
      Exceptions::ThrowArgumentError(String::Handle(
          zone, String::New("Callback kind does not match its isolate or "
                            "isolate-group owner.")));
    }
    if (kind == FfiCallbackKind::kIsolateGroupBoundClosureCallback &&
        !closure.IsNull()) {
      closure.EnsureDeeplyImmutable(zone);
    }
    const auto& descriptor = Array::Handle(
        zone, NewInterpreterCallbackDescriptor(zone, function, closure));
    auto* const owner = isolate != nullptr ? isolate->group() : isolate_group;
    CallbackContextRollback context(Thread::Current(), owner->api_state(),
                                    descriptor);
    const auto trampoline = CreateMetadataEntry(
        isolate, isolate_group,
        is_local ? TrampolineType::kSync
                 : TrampolineType::kSyncIsolateGroupBound,
        InterpreterFfiCallbackEntryPoint(), /*function_handle=*/nullptr,
        reinterpret_cast<uint64_t>(context.handle()), list_head);
    context.Release();
    return trampoline;
  }
  PersistentHandle* handle = nullptr;
  if (closure.IsNull()) {
    // If the closure is null, it means the target is a static function, so is
    // baked into the trampoline and is an ordinary sync callback.
    ASSERT((isolate != nullptr && isolate_group == nullptr &&
            function.GetFfiCallbackKind() ==
                FfiCallbackKind::kIsolateLocalStaticCallback) ||
           (isolate == nullptr && isolate_group != nullptr &&
            function.GetFfiCallbackKind() ==
                FfiCallbackKind::kIsolateGroupBoundStaticCallback));
  } else {
    ASSERT((isolate != nullptr && isolate_group == nullptr &&
            function.GetFfiCallbackKind() ==
                FfiCallbackKind::kIsolateLocalClosureCallback) ||
           (isolate == nullptr && isolate_group != nullptr &&
            function.GetFfiCallbackKind() ==
                FfiCallbackKind::kIsolateGroupBoundClosureCallback));

    if (function.GetFfiCallbackKind() ==
        FfiCallbackKind::kIsolateGroupBoundClosureCallback) {
      closure.EnsureDeeplyImmutable(zone);
    }

    auto* const handle_isolate_group =
        isolate != nullptr ? isolate->group() : isolate_group;
    handle = CreatePersistentHandle(handle_isolate_group, closure);
  }
  return CreateSyncFfiCallbackImpl(isolate, isolate_group, zone, function,
                                   handle, list_head);
}

FfiCallbackMetadata::Trampoline FfiCallbackMetadata::CreateSyncFfiCallbackImpl(
    Isolate* isolate,
    IsolateGroup* isolate_group,
    Zone* zone,
    const Function& function,
    PersistentHandle* closure,
    MetadataEntry** list_head) {
  TrampolineType trampoline_type = isolate != nullptr
                                       ? TrampolineType::kSync
                                       : TrampolineType::kSyncIsolateGroupBound;

#if defined(TARGET_ARCH_IA32)
  // On ia32, store the stack delta that we need to use when returning.
  const intptr_t stack_return_delta =
      function.FfiCSignatureReturnsStruct() && CallingConventions::kUsesRet4
          ? compiler::target::kWordSize
          : 0;
  if (stack_return_delta != 0) {
    ASSERT(stack_return_delta == 4);
    trampoline_type = isolate != nullptr
                          ? TrampolineType::kSyncStackDelta4
                          : TrampolineType::kSyncIsolateGroupBoundStackDelta4;
  }
#endif

  PersistentHandle* function_handle = nullptr;
  const uword target_entry_point = GetEntryPoint(zone, function);
#if defined(HOST_ARCH_ARM64) && defined(DART_DYNAMIC_MODULES)
  if (IsInterpretedTrampolineEntryPoint(target_entry_point)) {
    auto* const handle_isolate_group =
        isolate != nullptr ? isolate->group() : isolate_group;
    function_handle = CreatePersistentHandle(handle_isolate_group, function);
  }
#endif
  return CreateMetadataEntry(isolate, isolate_group, trampoline_type,
                             target_entry_point, function_handle,
                             reinterpret_cast<uint64_t>(closure), list_head);
}

FfiCallbackMetadata::Trampoline FfiCallbackMetadata::CreateAsyncFfiCallback(
    Isolate* isolate,
    Zone* zone,
    const Function& send_function,
    Dart_Port send_port,
    MetadataEntry** list_head) {
  if (IsRuntimeFfiCallbackFunction(send_function)) {
    if (!InterpreterFfiCallbacksSupported()) {
      Exceptions::ThrowUnsupportedError(
          "Interpreted FFI callbacks require native ARM64 Shorebird AOT.");
    }
    if (send_function.GetFfiCallbackKind() != FfiCallbackKind::kAsyncCallback) {
      Exceptions::ThrowArgumentError(String::Handle(
          zone,
          String::New("Listener registration requires an async callback.")));
    }
    const auto& descriptor = Array::Handle(
        zone, NewInterpreterCallbackDescriptor(
                  zone, send_function, Object::null_closure(), send_port));
    CallbackContextRollback context(Thread::Current(),
                                    isolate->group()->api_state(), descriptor);
    const auto trampoline = CreateMetadataEntry(
        isolate, /*target_isolate_group=*/nullptr, TrampolineType::kAsync,
        InterpreterFfiCallbackEntryPoint(), /*function_handle=*/nullptr,
        reinterpret_cast<uint64_t>(context.handle()), list_head);
    context.Release();
    return trampoline;
  }
  ASSERT(send_function.GetFfiCallbackKind() == FfiCallbackKind::kAsyncCallback);
  IsolateGroup* const isolate_group = nullptr;
  PersistentHandle* function_handle = nullptr;
  const uword target_entry_point = GetEntryPoint(zone, send_function);
#if defined(HOST_ARCH_ARM64) && defined(DART_DYNAMIC_MODULES)
  if (IsInterpretedTrampolineEntryPoint(target_entry_point)) {
    auto* const handle_isolate_group =
        isolate != nullptr ? isolate->group() : isolate_group;
    function_handle =
        CreatePersistentHandle(handle_isolate_group, send_function);
  }
#endif
  return CreateMetadataEntry(isolate, isolate_group, TrampolineType::kAsync,
                             target_entry_point, function_handle,
                             static_cast<uint64_t>(send_port), list_head);
}

FfiCallbackMetadata::Trampoline FfiCallbackMetadata::TrampolineOfMetadataEntry(
    MetadataEntry* metadata_entry) const {
  const uword start = MappingStart(reinterpret_cast<uword>(metadata_entry));
  MetadataEntry* metadata_entries =
      reinterpret_cast<MetadataEntry*>(start + MetadataOffset());
  const uword index = metadata_entry - metadata_entries;
  return start + offset_of_first_trampoline_in_page_ +
         index * kNativeCallbackTrampolineSize;
}

FfiCallbackMetadata::MetadataEntry*
FfiCallbackMetadata::MetadataEntryOfTrampoline(Trampoline trampoline) const {
  const uword start = MappingStart(trampoline);
  MetadataEntry* metadata_entries =
      reinterpret_cast<MetadataEntry*>(start + MetadataOffset());
  const uword index =
      (trampoline - start - offset_of_first_trampoline_in_page_) /
      kNativeCallbackTrampolineSize;
  return &metadata_entries[index];
}

FfiCallbackMetadata::Metadata
FfiCallbackMetadata::LookupMetadataForTrampolineUnlocked(
    Trampoline trampoline) const {
  return *MetadataEntryOfTrampoline(trampoline)->metadata();
}

ApiState* FfiCallbackMetadata::Metadata::api_state() const {
  return (is_isolate_group_bound() ? target_isolate_group_
                                   : target_isolate_->group())
      ->api_state();
}

}  // namespace dart
