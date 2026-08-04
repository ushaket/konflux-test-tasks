#!/usr/bin/env bash
set -euo pipefail

# Dry-run test for selective layer extraction.
# For each image ref, resolves the manifest, checks annotations and peeks
# at each layer, then reports which layers would be skipped vs downloaded.
# Uses an allowlist of file types ClamAV can meaningfully scan.

SCANNABLE_RE='\.(exe|com|dll|so|dylib|sh|bash|py|pyc|pl|rb|php|js|lua|ps1|class|jar|war|ear|zip|tar|gz|bz2|xz|7z|rar|cab|cpio|rpm|deb|apk|pdf|doc|docx|xls|xlsx|ppt|pptx|rtf|odt|ods|html|htm|svg|swf|png|jpg|jpeg|gif|bmp|xml|json|yaml|yml|toml|ini|cfg|md|txt|jinja|jinja2)$'

is_scannable() {
  local name="$1"
  [[ "$name" != *.* ]] && return 0
  [[ "$name" == */ ]] && return 1
  echo "$name" | grep -qiE "$SCANNABLE_RE"
}

peek_layer() {
  local repo="$1" digest="$2"
  local tmp
  tmp=$(mktemp)
  ( set +o pipefail
    oras blob fetch --output - "${repo}@${digest}" 2>/dev/null | head -c 65536 > "$tmp"
  ) 2>/dev/null || true
  { gzip -dc < "$tmp" | tar -t; } 2>/dev/null \
    || tar -tf "$tmp" 2>/dev/null \
    || true
  rm -f "$tmp"
}

test_image() {
  local image_ref="$1"
  echo "=== $image_ref ==="

  local raw_manifest
  raw_manifest=$(skopeo inspect --raw "docker://${image_ref}" 2>/dev/null)
  local media_type
  media_type=$(echo "$raw_manifest" | jq -r '.mediaType // ""')

  if echo "$media_type" | grep -q "list\|index"; then
    local digest
    digest=$(echo "$raw_manifest" | jq -r '
      .manifests[] | select(.platform.architecture=="amd64" and .platform.os=="linux") | .digest' | head -1)
    if [ -z "$digest" ]; then
      echo "  No linux/amd64 manifest found"
      return
    fi
    local repo="${image_ref%%[:@]*}"
    image_ref="${repo}@${digest}"
    echo "  Resolved to: $image_ref"
    raw_manifest=$(skopeo inspect --raw "docker://${image_ref}" 2>/dev/null)
  fi

  local repo="${image_ref%%@*}"
  repo="${repo%%:*}"

  local i=0 would_skip=0 would_download=0 total_skip_bytes=0 total_download_bytes=0
  while IFS=$'\t' read -r digest size mediatype title; do
    local human_size decision reason
    human_size=$(numfmt --to=iec "$size" 2>/dev/null || echo "${size}B")

    # Strategy 1: check annotation
    if [ -n "$title" ]; then
      if is_scannable "$title"; then
        decision="DOWNLOAD"
        reason="annotation: $title"
        ((would_download++)) || true
        ((total_download_bytes += size)) || true
      else
        decision="SKIP"
        reason="annotation: $title"
        ((would_skip++)) || true
        ((total_skip_bytes += size)) || true
      fi
    else
      # Strategy 2: peek at tar headers
      local files has_scannable=false
      files=$(peek_layer "$repo" "$digest")
      if [ -n "$files" ]; then
        while IFS= read -r f; do
          if is_scannable "$f"; then
            has_scannable=true
            break
          fi
        done <<< "$files"
      fi

      if [ -z "$files" ]; then
        decision="DOWNLOAD"
        reason="(peek failed)"
        ((would_download++)) || true
        ((total_download_bytes += size)) || true
      elif [ "$has_scannable" = true ]; then
        decision="DOWNLOAD"
        local sample
        sample=$(echo "$files" | grep -v '/$' | head -3 | tr '\n' ', ' | sed 's/,$//')
        reason="$sample"
        ((would_download++)) || true
        ((total_download_bytes += size)) || true
      else
        decision="SKIP"
        local sample
        sample=$(echo "$files" | grep -v '/$' | head -3 | tr '\n' ', ' | sed 's/,$//')
        reason="no scannable files: $sample"
        ((would_skip++)) || true
        ((total_skip_bytes += size)) || true
      fi
    fi

    printf "  Layer %2d: %-8s %8s  %s  [%s]\n" "$i" "$decision" "$human_size" "${digest:0:25}…" "$reason"
    ((i++)) || true
  done < <(echo "$raw_manifest" | jq -r '.layers[] | [.digest, (.size | tostring), (.mediaType // ""), (.annotations["org.opencontainers.image.title"] // "")] | @tsv')

  local skip_human download_human
  skip_human=$(numfmt --to=iec "$total_skip_bytes" 2>/dev/null || echo "${total_skip_bytes}B")
  download_human=$(numfmt --to=iec "$total_download_bytes" 2>/dev/null || echo "${total_download_bytes}B")
  echo ""
  echo "  Summary: $would_download download ($download_human), $would_skip skip ($skip_human)"
  echo ""
}

if [ $# -eq 0 ]; then
  echo "Usage: $0 <image-ref> [image-ref...]"
  echo ""
  echo "Examples:"
  echo "  $0 quay.io/centos/centos:stream9"
  echo "  $0 docker.io/library/python:3.12-slim"
  echo "  $0 registry.redhat.io/rhai/modelcar-qwen3-5-397b-a17b-fp8-dynamic:3.0"
  exit 1
fi

for ref in "$@"; do
  test_image "$ref"
done
