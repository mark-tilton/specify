#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BUILD="$ROOT/build"
SHADER_OUT="$BUILD/shaders"

mkdir -p "$SHADER_OUT" "$BUILD/.live"

build_shaders() {
	echo "[specify] compiling SPIR-V shaders..."
	glslc -fshader-stage=vert "$ROOT/shaders/rect.vert"  -o "$SHADER_OUT/rect.vert.spv"
	glslc -fshader-stage=frag "$ROOT/shaders/rect.frag"  -o "$SHADER_OUT/rect.frag.spv"
	glslc -fshader-stage=vert "$ROOT/shaders/glyph.vert" -o "$SHADER_OUT/glyph.vert.spv"
	glslc -fshader-stage=frag "$ROOT/shaders/glyph.frag" -o "$SHADER_OUT/glyph.frag.spv"
	glslc -fshader-stage=vert "$ROOT/shaders/image.vert" -o "$SHADER_OUT/image.vert.spv"
	glslc -fshader-stage=frag "$ROOT/shaders/image.frag" -o "$SHADER_OUT/image.frag.spv"
}

build_app() {
	echo "[specify] compiling hot-reloadable app (specify_app.so)..."
	local tmp_so="$BUILD/specify_app.so.tmp"
	local final_so="$BUILD/specify_app.so"
	odin build "$ROOT/src/app" \
		-collection:specify="$ROOT/src" \
		-build-mode:shared \
		-debug \
		-out:"$tmp_so"
	mv -f "$tmp_so" "$final_so"
	echo "[specify] ready: $final_so"
}

build_host() {
	echo "[specify] compiling permanent host (build/specify)..."
	local tmp_bin="$BUILD/specify.tmp"
	odin build "$ROOT/src/host" \
		-collection:specify="$ROOT/src" \
		-debug \
		-out:"$tmp_bin"
	mv -f "$tmp_bin" "$BUILD/specify"
	echo "[specify] ready: $BUILD/specify"
}

build_mcp() {
	echo "[specify] compiling permission-enforced MCP server (build/specify-mcp)..."
	local tmp_bin="$BUILD/specify-mcp.tmp"
	odin build "$ROOT/src/mcp" \
		-collection:specify="$ROOT/src" \
		-debug \
		-out:"$tmp_bin"
	mv -f "$tmp_bin" "$BUILD/specify-mcp"
	echo "[specify] ready: $BUILD/specify-mcp"
}

install_bins() {
	local bin_dir="${XDG_BIN_HOME:-$HOME/.local/bin}"
	mkdir -p "$bin_dir"
	ln -sfn "$BUILD/specify" "$bin_dir/specify"
	ln -sfn "$BUILD/specify-mcp" "$bin_dir/specify-mcp"
	echo "[specify] installed: $bin_dir/specify -> $BUILD/specify"
	echo "[specify] installed: $bin_dir/specify-mcp -> $BUILD/specify-mcp"
}

case "${1:-all}" in
	shaders)
		build_shaders
		;;
	app)
		build_app
		;;
	host)
		build_host
		;;
	mcp)
		build_mcp
		;;
	all)
		build_shaders
		build_app
		build_host
		build_mcp
		;;
	install)
		build_shaders
		build_app
		build_host
		build_mcp
		install_bins
		;;
	run)
		build_shaders
		build_app
		build_host
		build_mcp
		shift || true
		exec "$BUILD/specify" "$@"
		;;
	*)
		echo "Usage: $0 [all|shaders|app|host|mcp|install|run]"
		exit 1
		;;
esac
