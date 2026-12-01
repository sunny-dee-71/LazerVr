#include "common/http/client.h"
#include <doctest/doctest.h>

TEST_CASE("rclone release downloads are limited to official x64 assets") {
  using venture::http::allowed_rclone_release_url;
  CHECK(allowed_rclone_release_url(
      "https://github.com/rclone/rclone/releases/download/v1.76.0/"
      "rclone-v1.76.0-windows-amd64.zip"));
  CHECK(allowed_rclone_release_url(
      "https://github.com/rclone/rclone/releases/download/v1.76.0/"
      "rclone-v1.76.0-linux-amd64.zip"));
  CHECK(allowed_rclone_release_url(
      "https://release-assets.githubusercontent.com/"
      "github-production-release-asset/123/file.zip?signature=valid"));
  CHECK_FALSE(allowed_rclone_release_url(
      "https://release-assets.githubusercontent.com/other/file.zip?signature=valid"));
  CHECK_FALSE(allowed_rclone_release_url(
      "http://github.com/rclone/rclone/releases/download/v1.76.0/"
      "rclone-v1.76.0-windows-amd64.zip"));
  CHECK_FALSE(allowed_rclone_release_url(
      "https://github.com/other/rclone/releases/download/v1.76.0/"
      "rclone-v1.76.0-windows-amd64.zip"));
  CHECK_FALSE(allowed_rclone_release_url(
      "https://github.com/rclone/rclone/releases/download/v1.76.0/"
      "rclone-v1.75.0-windows-amd64.zip"));
  CHECK_FALSE(allowed_rclone_release_url(
      "https://github.com/rclone/rclone/releases/download/v1.76.0/"
      "rclone-v1.76.0-linux-arm64.zip"));
  CHECK_FALSE(allowed_rclone_release_url(
      "https://attacker.example/rclone-v1.76.0-linux-amd64.zip"));
}
