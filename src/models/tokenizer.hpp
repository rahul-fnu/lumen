#pragma once

#include <utf8proc.h>
#include <algorithm>
#include <cctype>
#include <cstdint>
#include <filesystem>
#include <fstream>
#include <stdexcept>
#include <string>
#include <unordered_map>
#include <vector>

namespace lumen {
using Tokens = std::vector<int64_t>;
constexpr size_t maxTokens = 128;

inline bool ideograph(int32_t c) {
    return (c >= 0x3400 && c <= 0x4dbf) || (c >= 0x4e00 && c <= 0x9fff) ||
           (c >= 0xf900 && c <= 0xfaff) || (c >= 0x20000 && c <= 0x2fa1f);
}

class Tokenizer {
    std::unordered_map<std::string, int64_t> vocab;

public:
    explicit Tokenizer(const std::filesystem::path& directory) {
        std::ifstream file(directory / "vocab.txt");
        vocab.reserve(30522);
        int64_t id = 0;
        for (std::string line; std::getline(file, line);)
            vocab.emplace(line, id++);
        if (id != 30522 || vocab.at("[CLS]") != 101 || vocab.at("[SEP]") != 102)
            throw std::runtime_error("Missing or invalid MiniLM vocabulary");
    }

private:
    void wordpiece(const std::string& word, Tokens& ids) const {
        if (word.empty() || ids.size() >= maxTokens - 1) return;
        if (auto it = vocab.find(word); it != vocab.end()) {
            ids.push_back(it->second);
            return;
        }
        size_t saved = ids.size();
        if (word.size() > 400) {
            ids.push_back(100);
            return;
        }
        for (size_t pos = 0; pos < word.size() && ids.size() < maxTokens - 1;) {
            size_t end = word.size();
            for (; end > pos; --end) {
                if (end != word.size() && (word[end] & 0xc0) == 0x80) continue;
                std::string part = pos ? "##" : "";
                part.append(word, pos, end - pos);
                if (auto it = vocab.find(part); it != vocab.end()) {
                    ids.push_back(it->second);
                    break;
                }
            }
            if (end == pos) {
                ids.resize(saved);
                ids.push_back(100);
                return;
            }
            pos = end;
        }
    }

public:
    Tokens tokenize(const std::string& text) const {
        Tokens ids{101};
        ids.reserve(maxTokens);
        std::string word;
        auto flush = [&] { wordpiece(word, ids); word.clear(); };
        auto bytes = reinterpret_cast<const uint8_t*>(text.data());
        for (size_t pos = 0; pos < text.size() && ids.size() < maxTokens - 1;) {
            int32_t cp;
            auto n = utf8proc_iterate(bytes + pos, text.size() - pos, &cp);
            if (n < 0) { ++pos; continue; }
            pos += n;
            auto cat = utf8proc_category(cp);
            if (cp == '\t' || cp == '\n' || cp == '\r' || cat == UTF8PROC_CATEGORY_ZS) {
                flush();
                continue;
            }
            if (cp == 0xfffd || cat == UTF8PROC_CATEGORY_CC || cat == UTF8PROC_CATEGORY_CF) continue;
            bool split = (cp < 128 && std::ispunct(cp)) ||
                         (cat >= UTF8PROC_CATEGORY_PC && cat <= UTF8PROC_CATEGORY_PO) || ideograph(cp);
            if (split) flush();
            // BERT uncased lowercases and strips combining accents before WordPiece.
            int32_t chars[32];
            auto len = utf8proc_decompose_char(utf8proc_tolower(cp), chars, 32, UTF8PROC_DECOMPOSE, nullptr);
            for (int j = 0; j < len && j < 32; ++j) {
                if (utf8proc_category(chars[j]) == UTF8PROC_CATEGORY_MN) continue;
                uint8_t buf[4];
                auto count = utf8proc_encode_char(chars[j], buf);
                word.append(reinterpret_cast<char*>(buf), count);
            }
            if (split) flush();
        }
        flush();
        ids.push_back(102);
        return ids;
    }
};

} // namespace lumen
