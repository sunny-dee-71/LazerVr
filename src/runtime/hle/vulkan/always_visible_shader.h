#pragma once

#include <atomic>
#include <cstdint>
#include <cstring>
#include <string_view>
#include <vector>

#include <vulkan/vulkan.h>

#include "common/log.h"

namespace venture::vulkan {
class AlwaysVisibleShaderPipelines {
 public:
  AlwaysVisibleShaderPipelines(std::uint32_t count,
                               const VkGraphicsPipelineCreateInfo* info) {
    if (!count || !info) return;

    // Single scan: collect indices of pipelines that use the target shader.
    // Stays unallocated in the common no-match case.
    std::vector<std::uint32_t> matches;
    for (std::uint32_t i = 0; i < count; ++i)
      if (uses_target_shader(info[i])) matches.push_back(i);
    if (matches.empty()) return;

    // Copy the batch once (data() must return a contiguous array), but size
    // the override storage to the number of matches, not the batch size.
    // These vectors are never resized after this point, so pointers into
    // them stay valid for the lifetime of the object.
    const std::size_t n = matches.size();
    pipelines_.assign(info, info + count);
    depth_states_.resize(n);
    rasterization_states_.resize(n);
    dynamic_states_.resize(n);
    dynamic_state_values_.resize(n);

    bool removed_dynamic_state = false;
    bool missing_state = false;
    bool dynamic_compare_op = false;

    for (std::size_t k = 0; k < n; ++k) {
      const auto& src = info[matches[k]];
      auto& dst = pipelines_[matches[k]];

      if (!src.pDepthStencilState || !src.pRasterizationState) {
        missing_state = true;
        continue;
      }

      // If the compare op is dynamic, the static value is ignored by the
      // driver and may be arbitrary, so the depth direction (reversed-Z or
      // not) cannot be determined here. Skip rather than guess the bias sign.
      if (has_dynamic_state(src.pDynamicState,
                            VK_DYNAMIC_STATE_DEPTH_COMPARE_OP_EXT)) {
        dynamic_compare_op = true;
        continue;
      }

      const VkCompareOp src_op = src.pDepthStencilState->depthCompareOp;
      const bool reversed_z = src_op == VK_COMPARE_OP_GREATER ||
                              src_op == VK_COMPARE_OP_GREATER_OR_EQUAL;

      depth_states_[k] = *src.pDepthStencilState;
      depth_states_[k].depthTestEnable = VK_TRUE;
      depth_states_[k].depthWriteEnable = VK_TRUE;
      depth_states_[k].depthCompareOp = VK_COMPARE_OP_ALWAYS;
      depth_states_[k].depthBoundsTestEnable = VK_FALSE;

      rasterization_states_[k] = *src.pRasterizationState;
      // Don't force CULL_MODE_NONE: with depth test ALWAYS, draw order decides
      // visibility, so drawn back faces land on top of front faces. Keep the
      // original culling; if the pipeline was double-sided, cull back faces
      // (skipped when cull mode or winding is dynamic, since the static value
      // is ignored or "back" is unknown).
      if (cull_back_faces_if_none &&
          rasterization_states_[k].cullMode == VK_CULL_MODE_NONE &&
          !has_dynamic_state(src.pDynamicState,
                             VK_DYNAMIC_STATE_CULL_MODE_EXT) &&
          !has_dynamic_state(src.pDynamicState,
                             VK_DYNAMIC_STATE_FRONT_FACE_EXT))
        rasterization_states_[k].cullMode = VK_CULL_MODE_BACK_BIT;
      rasterization_states_[k].depthBiasEnable = VK_TRUE;
      rasterization_states_[k].depthBiasConstantFactor =
          reversed_z ? near_depth_bias : -near_depth_bias;
      rasterization_states_[k].depthBiasSlopeFactor = 0.0f;
      // A nonzero clamp would silently cap the huge bias and weaken the
      // override; 0 disables clamping and is always valid.
      rasterization_states_[k].depthBiasClamp = 0.0f;

      dst.pDepthStencilState = &depth_states_[k];
      dst.pRasterizationState = &rasterization_states_[k];

      if (src.pDynamicState) {
        const auto& dyn = *src.pDynamicState;
        auto& remaining = dynamic_state_values_[k];
        remaining.reserve(dyn.dynamicStateCount);
        for (std::uint32_t j = 0; j < dyn.dynamicStateCount; ++j) {
          const VkDynamicState state = dyn.pDynamicStates[j];
          if (overridden_dynamic_state(state))
            removed_dynamic_state = true;
          else
            remaining.push_back(state);
        }
        if (remaining.size() != dyn.dynamicStateCount) {
          dynamic_states_[k] = dyn;
          dynamic_states_[k].dynamicStateCount =
              static_cast<std::uint32_t>(remaining.size());
          dynamic_states_[k].pDynamicStates = remaining.data();
          dst.pDynamicState = &dynamic_states_[k];
        }
      }
      changed_ = true;
    }

    if (changed_ && !reported_match_.exchange(true, std::memory_order_relaxed))
      log::info("vulkan",
                "Always-visible shader override applied for SPIR-V entry point {}",
                entry_point);
    if (removed_dynamic_state &&
        !reported_dynamic_state_.exchange(true, std::memory_order_relaxed))
      log::info("vulkan",
                "Always-visible shader override made depth and bias state static for its pipeline");
    if (missing_state &&
        !reported_missing_state_.exchange(true, std::memory_order_relaxed))
      log::warn("vulkan",
                "Always-visible shader override skipped for a pipeline without static depth or rasterization state");
    if (dynamic_compare_op &&
        !reported_dynamic_compare_op_.exchange(true,
                                               std::memory_order_relaxed))
      log::warn("vulkan",
                "Always-visible shader override skipped for a pipeline with dynamic depth compare op (depth direction unknown)");
  }

  // The object holds pointers into its own vectors, so a copy would point at
  // the original's storage. Moves are safe (vector buffers keep their address).
  AlwaysVisibleShaderPipelines(const AlwaysVisibleShaderPipelines&) = delete;
  AlwaysVisibleShaderPipelines& operator=(const AlwaysVisibleShaderPipelines&) =
      delete;
  AlwaysVisibleShaderPipelines(AlwaysVisibleShaderPipelines&&) noexcept =
      default;
  AlwaysVisibleShaderPipelines& operator=(
      AlwaysVisibleShaderPipelines&&) noexcept = default;

  const VkGraphicsPipelineCreateInfo* data(
      const VkGraphicsPipelineCreateInfo* original) const {
    return changed_ ? pipelines_.data() : original;
  }

 private:
  // string_view over a literal, so data() is null-terminated and safe for strcmp.
  static constexpr std::string_view entry_point = "main_0000625c_8bf2bac7";
  static constexpr float near_depth_bias = 1.0e8f;
  // If the original pipeline had no culling, cull back faces so they can't
  // draw over front faces. Set false to keep double-sided pipelines as-is.
  static constexpr bool cull_back_faces_if_none = true;

  std::vector<VkGraphicsPipelineCreateInfo> pipelines_;
  std::vector<VkPipelineDepthStencilStateCreateInfo> depth_states_;
  std::vector<VkPipelineRasterizationStateCreateInfo> rasterization_states_;
  std::vector<VkPipelineDynamicStateCreateInfo> dynamic_states_;
  std::vector<std::vector<VkDynamicState>> dynamic_state_values_;
  bool changed_{};

  // strcmp avoids the strlen that std::string_view(pName) would do per stage.
  static bool uses_target_shader(const VkGraphicsPipelineCreateInfo& p) {
    for (std::uint32_t j = 0; j < p.stageCount; ++j) {
      const auto& s = p.pStages[j];
      if (s.stage == VK_SHADER_STAGE_FRAGMENT_BIT && s.pName &&
          std::strcmp(s.pName, entry_point.data()) == 0)
        return true;
    }
    return false;
  }

  static bool has_dynamic_state(const VkPipelineDynamicStateCreateInfo* d,
                                VkDynamicState state) {
    if (!d) return false;
    for (std::uint32_t j = 0; j < d->dynamicStateCount; ++j)
      if (d->pDynamicStates[j] == state) return true;
    return false;
  }

  static bool overridden_dynamic_state(VkDynamicState state) {
    switch (state) {
      case VK_DYNAMIC_STATE_DEPTH_TEST_ENABLE_EXT:
      case VK_DYNAMIC_STATE_DEPTH_WRITE_ENABLE_EXT:
      case VK_DYNAMIC_STATE_DEPTH_COMPARE_OP_EXT:
      case VK_DYNAMIC_STATE_DEPTH_BOUNDS_TEST_ENABLE_EXT:
      case VK_DYNAMIC_STATE_DEPTH_BIAS:
      case VK_DYNAMIC_STATE_DEPTH_BIAS_ENABLE_EXT:
        return true;
      default:
        return false;
    }
  }

  inline static std::atomic<bool> reported_match_{};
  inline static std::atomic<bool> reported_dynamic_state_{};
  inline static std::atomic<bool> reported_missing_state_{};
  inline static std::atomic<bool> reported_dynamic_compare_op_{};
};
}  // namespace venture::vulkan