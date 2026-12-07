// Copyright 2019 The Dawn & Tint Authors
//
// Redistribution and use in source and binary forms, with or without
// modification, are permitted provided that the following conditions are met:
//
// 1. Redistributions of source code must retain the above copyright notice, this
//    list of conditions and the following disclaimer.
//
// 2. Redistributions in binary form must reproduce the above copyright notice,
//    this list of conditions and the following disclaimer in the documentation
//    and/or other materials provided with the distribution.
//
// 3. Neither the name of the copyright holder nor the names of its
//    contributors may be used to endorse or promote products derived from
//    this software without specific prior written permission.
//
// THIS SOFTWARE IS PROVIDED BY THE COPYRIGHT HOLDERS AND CONTRIBUTORS "AS IS"
// AND ANY EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT LIMITED TO, THE
// IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS FOR A PARTICULAR PURPOSE ARE
// DISCLAIMED. IN NO EVENT SHALL THE COPYRIGHT HOLDER OR CONTRIBUTORS BE LIABLE
// FOR ANY DIRECT, INDIRECT, INCIDENTAL, SPECIAL, EXEMPLARY, OR CONSEQUENTIAL
// DAMAGES (INCLUDING, BUT NOT LIMITED TO, PROCUREMENT OF SUBSTITUTE GOODS OR
// SERVICES; LOSS OF USE, DATA, OR PROFITS; OR BUSINESS INTERRUPTION) HOWEVER
// CAUSED AND ON ANY THEORY OF LIABILITY, WHETHER IN CONTRACT, STRICT LIABILITY,
// OR TORT (INCLUDING NEGLIGENCE OR OTHERWISE) ARISING IN ANY WAY OUT OF THE USE
// OF THIS SOFTWARE, EVEN IF ADVISED OF THE POSSIBILITY OF SUCH DAMAGE.

// h9's copy of Dawn's WireDeserializeAllocator.cpp (at the pin in
// scripts/pins.sh), built into libwebgpu_h9 in its place. Dawn's frees
// every allocation after each command; a command over 2 KB, such as a
// readback's map data (600 KB a token for llama.cpp's logits), then costs
// a fresh malloc, which musl serves with mmap: every page of it faults on
// first touch, about 1.5 ms for 600 KB in a guest. This one keeps the
// largest allocation across Reset and reuses it, with the same class, so
// Dawn's header and every caller are unchanged.

#include "src/dawn/wire/WireDeserializeAllocator.h"

#include <algorithm>
#include <utility>

#include "src/utils/compiler.h"

namespace dawn::wire {
WireDeserializeAllocator::WireDeserializeAllocator() {
    Reset();
}

WireDeserializeAllocator::~WireDeserializeAllocator() {
    mCurrentBuffer = mStaticBuffer;
    mAllocations.clear();
}

std::optional<Span<std::byte>> WireDeserializeAllocator::TryGetSpace(size_t size) {
    // Return space in the current buffer if possible first.
    if (mCurrentBuffer.size() >= size) {
        return mCurrentBuffer.TakeFirst(size);
    }

    // Then the allocation kept from before the last Reset, while it's
    // unused: the only one, and the current buffer still the static one.
    if (mAllocations.size() == 1 && mAllocations[0].size() >= size) {
        const std::byte* cur = mCurrentBuffer.data();
        const std::byte* s = mStaticBuffer.data();
        if (cur >= s && cur <= s + mStaticBuffer.size()) {
            mCurrentBuffer = mAllocations[0];
            return TryGetSpace(size);
        }
    }

    // Otherwise allocate a new buffer and try again.
    size_t allocationSize = std::max(size, kDefaultBufferSize);
    auto allocation =
        // SAFETY: This is a pool allocation that will be initialized when it's suballocated.
        DAWN_UNSAFE_BUFFERS(HeapArray<std::byte>::Uninit(allocationSize, std::nothrow));
    if (!allocation) {
        return std::nullopt;
    }

    mCurrentBuffer = allocation;
    mAllocations.push_back(std::move(allocation));
    return TryGetSpace(size);
}

void WireDeserializeAllocator::Reset() {
    // The initial buffer is the inline buffer so that some allocations can be skipped
    mCurrentBuffer = mStaticBuffer;
    // Keep the largest allocation, up to 64 MiB, for the next command.
    constexpr size_t kKeepMax = 64u << 20;
    size_t best = mAllocations.size();
    for (size_t i = 0; i < mAllocations.size(); i++) {
        if (mAllocations[i].size() <= kKeepMax &&
            (best == mAllocations.size() || mAllocations[i].size() > mAllocations[best].size())) {
            best = i;
        }
    }
    if (best == mAllocations.size()) {
        mAllocations.clear();
        return;
    }
    if (best != 0) {
        std::swap(mAllocations[0], mAllocations[best]);
    }
    mAllocations.resize(1);
}
}  // namespace dawn::wire
