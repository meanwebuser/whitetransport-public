#!/usr/bin/env bash

wt_darwin_arch_input() {
  if [[ -n "${1:-}" ]]; then
    printf '%s\n' "$1"
  elif [[ -n "${WT_MACOS_GOARCH:-}" ]]; then
    printf '%s\n' "$WT_MACOS_GOARCH"
  else
    uname -m
  fi
}

wt_resolve_darwin_goarch() {
  local raw_arch
  raw_arch="$(wt_darwin_arch_input "${1:-}")"
  case "$raw_arch" in
    x86_64|amd64)
      printf 'amd64\n'
      ;;
    arm64|aarch64)
      printf 'arm64\n'
      ;;
    *)
      echo "unsupported Darwin architecture: $raw_arch" >&2
      return 64
      ;;
  esac
}

wt_resolve_darwin_mach_arch() {
  local goarch
  goarch="$(wt_resolve_darwin_goarch "${1:-}")" || return
  case "$goarch" in
    amd64)
      printf 'x86_64\n'
      ;;
    arm64)
      printf 'arm64\n'
      ;;
  esac
}

wt_resolve_wails_platform() {
  local goarch
  goarch="$(wt_resolve_darwin_goarch "${1:-}")" || return
  printf 'darwin/%s\n' "$goarch"
}
