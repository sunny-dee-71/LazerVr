#pragma once
#include "launcher/assets/texture_cache.h"
#include "launcher/vr_source.h"
#include "launcher/worker.h"
#include <atomic>

namespace venture::launcher {
class VrSourceView {
public:
  VrSourceView(fs::path data, std::function<void()> wake);
  ~VrSourceView();
  void drain(const std::function<void(std::string_view)>& art_changed);
  void draw(TextureCache& textures,
            const std::function<void(const vr_source::Game&)>& download);

private:
  fs::path data_;
  Worker worker_;
  std::vector<vr_source::Game> games_;
  std::vector<const vr_source::Game*> filtered_;
  std::vector<std::string> fresh_art_;
  std::string error_, search_, selected_;
  std::string filtered_search_;
  int sort_ = 0;           
  int filtered_sort_ = -1;
  bool open_modal_ = false; 
  std::atomic<double> progress_{-1};
  bool requested_ = false, loading_ = false;
  void refresh();
};
} // namespace venture::launcher
