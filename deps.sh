#!/bin/bash
set -euo pipefail
mkdir -p .build
cd .build

fetch() {
    local file=$1 url=$2 digest=$3
    if [[ ! -f "$file" ]]; then
        curl -fsSL --retry 2 "$url" -o "$file.part"
        mv "$file.part" "$file"
    fi
    if command -v sha256sum >/dev/null; then
        echo "$digest  $file" | sha256sum -c -
    else
        echo "$digest  $file" | shasum -a 256 -c -
    fi
}

if [[ $1 == model || $1 == coreml-model ]]; then
    mkdir -p model
    base=https://huggingface.co/Xenova/all-MiniLM-L6-v2/resolve/751bff37182d3f1213fa05d7196b954e230abad9
    fetch model/vocab.txt "$base/vocab.txt" 07eced375cec144d27c900241f3e339478dec958f92fddbc551f295c992038a3
    if [[ $1 == model ]]; then
        fetch model/model_quantized.onnx "$base/onnx/model_quantized.onnx" afdb6f1a0e45b715d0bb9b11772f032c399babd23bfc31fed1c170afc848bdb1
    else
        base=https://huggingface.co/haihengh/all-MiniLM-L6-v2-coreml/resolve/c683f20435a63c9884472f5de9f56865e865fd99/all-minilm-l6-v2.mlpackage
        pkg=model/MiniLM.mlpackage
        mkdir -p "$pkg/Data/com.apple.CoreML/weights"
        fetch "$pkg/Manifest.json" "$base/Manifest.json" 550e4c51f2dcb47dfd58d2249663c379dc4ceb633be6cc7355fe4f56f369cec7
        fetch "$pkg/Data/com.apple.CoreML/model.mlmodel" "$base/Data/com.apple.CoreML/model.mlmodel" 6201aeebdc5d31966147fc286890a7c4eb9cff31bce925b683dc5a6ac62497c7
        fetch "$pkg/Data/com.apple.CoreML/weights/weight.bin" "$base/Data/com.apple.CoreML/weights/weight.bin" 84cbd97f75e18368c9ba9566bb51614f8f7d56f659c171124bf4447cc2145bde
    fi
    exit
fi

mkdir -p include/usearch lib licenses
if [[ $1 == headers ]]; then
    fetch usearch.tgz https://codeload.github.com/unum-cloud/usearch/tar.gz/refs/tags/v2.26.6 a92f5894c98564c04c9028fa9b2f29822e9ee5e94c3f16ad60937e92c77b2f62
    fetch utf8proc.tgz https://codeload.github.com/JuliaStrings/utf8proc/tar.gz/refs/tags/v2.10.0 6f4f1b639daa6dca9f80bc5db1233e9cbaa31a67790887106160b33ef743f136
    for file in index.hpp index_dense.hpp index_plugins.hpp; do
        tar -xOzf usearch.tgz "USearch-2.26.6/include/usearch/$file" > "include/usearch/$file"
    done
    for file in utf8proc.c utf8proc_data.c utf8proc.h; do
        tar -xOzf utf8proc.tgz "utf8proc-2.10.0/$file" > "include/$file"
    done
    tar -xOzf usearch.tgz USearch-2.26.6/LICENSE > licenses/usearch.txt
    tar -xOzf utf8proc.tgz utf8proc-2.10.0/LICENSE.md > licenses/utf8proc.txt
    exit
fi

[[ $1 == ort ]] || { echo "Unknown dependency group: $1" >&2; exit 1; }
case "$(uname -s)-$(uname -m)" in
    Darwin-arm64) target=osx-arm64; digest=cab6dcbd77e7ec775390e7b73a8939d45fec3379b017c7cb74f5b204c1a1cc07 ;;
    Darwin-x86_64) target=osx-x86_64; digest=e4ec94a7696de74fb1b12846569aa94e499958af6ffa186022cfde16c9d617f0 ;;
    Linux-x86_64) target=linux-x64; digest=8344d55f93d5bc5021ce342db50f62079daf39aaafb5d311a451846228be49b3 ;;
    *) echo "Unsupported build platform" >&2; exit 1 ;;
esac
ort=onnxruntime-$target-1.22.0
fetch "$target.tgz" "https://github.com/microsoft/onnxruntime/releases/download/v1.22.0/$ort.tgz" "$digest"
for file in onnxruntime_c_api.h onnxruntime_cxx_api.h onnxruntime_cxx_inline.h onnxruntime_float16.h; do
    tar -xOzf "$target.tgz" "$ort/include/$file" > "include/$file"
done
if [[ "$target" == linux-* ]]; then
    tar -xOzf "$target.tgz" "$ort/lib/libonnxruntime.so.1.22.0" > lib/libonnxruntime.so.1
else
    tar -xOzf "$target.tgz" "$ort/lib/libonnxruntime.1.22.0.dylib" > lib/libonnxruntime.1.22.0.dylib
fi
tar -xOzf "$target.tgz" "$ort/LICENSE" > licenses/onnxruntime.txt
tar -xOzf "$target.tgz" "$ort/ThirdPartyNotices.txt" > licenses/ThirdPartyNotices.txt
