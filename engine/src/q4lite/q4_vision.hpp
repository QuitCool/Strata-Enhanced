// src/q4lite/q4_vision.hpp - pictures for strata-q4-lite (--vision Qwen4-35B-A3B-Vision.strata).
//
// The picture reader is Ling's in-engine encoder (src/ling32/ling32_vision.cpp on the CPU, ling32_vision_gpu.cu on the card: the same 27-block Qwen vision tower, float32 kernels) generalised for the
// Qwen4 file (VisionCfg::qwen: the file's tensor table, the merger fc1 / fc2 shapes, mean / std 0.5, the model processor's M-RoPE layout).  What this header adds is the engine side:
//   * Q4Vision::init reads the file's HEADER only (config + tensor table + sizes): a missing, truncated or foreign file makes init fail with a message and the engine runs text only;
//   * the weights go to the card at the first picture (VisionGpu, lazily) and stay (idle unload is opt-in: the VRAM is reserved for them at start, see q4_main --vision-reserve-mib);
//     a picture that does not fit on the card goes through the CPU encoder, the next one tries the card again;
//   * build() turns a prompt with ONE <|image_pad|> per picture (inside <|vision_start|> ... <|vision_end|>) into the expanded prompt, the picture rows and the M-RoPE table.
#pragma once

#include "ling32_vision_gpu.hpp"
#include "strata/ling32/ling32_vision.hpp"

#include <algorithm>
#include <chrono>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <deque>
#include <memory>
#include <string>
#include <vector>

namespace strata::q4lite {

struct VisionOpts {
    std::string file;
    std::string backend = "auto";   // auto | gpu | cpu  (auto: the card, the CPU encoder for a picture the card cannot take)
    double idle_s = 0.0;            // > 0: free the card's copy of the weights after this many idle seconds (0: keep)
    int threads = 0;                // CPU encoder threads (0 = all)
    int device = 0;
    int64_t max_pixels = 0;         // > 0: a smaller budget than the reader's 1024 tokens (--vision-max-pixels)
};

struct MmPrompt {
    std::vector<int> ids;                 // the prompt with every placeholder expanded to its run
    std::vector<float> emb;               // [picture tokens][D], pictures in prompt order
    std::vector<const float*> row;        // per prompt token: its picture row (into emb), or null for a text token
    std::vector<int32_t> table;           // M-RoPE (t, h, w) of the cells 0 .. cells-1 (cells >= ids.size(): the text that follows the prompt)
    std::vector<int> tokens;              // picture tokens of each picture
    double encode_ms = 0;
    bool any_cpu = false;                 // a picture went through the CPU encoder
    int cached_hits = 0;                  // pictures served from the host-RAM embedding cache
    int D = 0;
};

class Q4Vision {
public:
    // the header of the file: the reader's config and tensor table.  false + err: pictures are off (the model runs text)
    bool init(const VisionOpts& o, std::string& err) {
        o_ = o;
        ling32::VisionWeights probe;
        if (!probe.load(o.file, err, true)) return false;
        if (!probe.c.qwen) { err = "not a Qwen4 vision file (" + o.file + ")"; return false; }
        cfg_ = probe.c;
        if (o.backend != "auto" && o.backend != "gpu" && o.backend != "cpu") { err = "--vision-device must be auto, gpu or cpu"; return false; }
        use_gpu_ = o.backend != "cpu";
        return true;
    }
    const ling32::VisionCfg& cfg() const { return cfg_; }
    std::string backend() const { return use_gpu_ ? "gpu" : "cpu"; }
    // what the card needs for the weights and one picture of `tokens` tokens (the engine reserves this at start)
    static uint64_t device_need_bytes(const ling32::VisionCfg& c, int tokens) {
        const uint64_t S = static_cast<uint64_t>(tokens) * c.merge * c.merge;
        const uint64_t weights = 2ull * (static_cast<uint64_t>(c.depth) * (3ull * c.hidden * c.hidden + c.hidden * c.hidden + 2ull * c.hidden * c.ffn) + static_cast<uint64_t>(c.pos_side) * c.pos_side * c.hidden +
                                         static_cast<uint64_t>(c.mid()) * c.merged_dim() + static_cast<uint64_t>(c.out_dim) * c.mid());
        const uint64_t scratch = 4ull * S * (3ull * c.hidden + 3ull * c.hidden + c.ffn + c.patch_vals()) + 4ull * tokens * (c.mid() + c.out_dim) + 8ull * S;
        return weights + scratch + (64ull << 20);
    }

    // ids: the prompt with one <|image_pad|> per picture (or already expanded runs); files: the pictures in prompt order.  cells: rows of the M-RoPE table (the context size)
    bool build(const std::vector<int>& ids_in, const std::vector<std::string>& files, int cells, int D, MmPrompt& mp, std::string& err) {
        const auto t0 = std::chrono::steady_clock::now();
        ling32::VisionCfg c = cfg_;
        if (o_.max_pixels > 0) c.max_pixels = std::min<int64_t>(c.max_pixels, o_.max_pixels);
        if (c.out_dim != D) { err = "the picture reader's output width " + std::to_string(c.out_dim) + " is not the model's " + std::to_string(D); return false; }
        mp.cached_hits = 0;
        const size_t vcache_max = vision_cache_limit();
        std::vector<ling32::PreparedImage> ims(files.size());
        std::vector<std::vector<float>> pre(files.size());   // rows of .sve test records or host-RAM cache hits
        std::vector<ImgKey> keys(files.size());
        std::vector<bool> key_ok(files.size(), false);
        std::vector<bool> from_cache(files.size(), false);
        std::vector<int> tok;
        std::vector<std::pair<int, int>> grids;
        for (size_t i = 0; i < files.size(); ++i) {
            const bool is_sve = files[i].size() > 4 && files[i].compare(files[i].size() - 4, 4, ".sve") == 0;
            if (is_sve) {   // test hook: a finished picture record (strata-vision's own output) instead of a picture: the same engine path with the reference reader's rows
                if (!load_sve(files[i], pre[i], ims[i], err)) return false;
                tok.push_back(ims[i].tokens());
                grids.push_back({ims[i].gh, ims[i].gw});
                continue;
            }
            if (vcache_max > 0 && hash_image_file(files[i], c.max_pixels, D, keys[i])) {
                key_ok[i] = true;
                if (const CachedImg* hit = cache_lookup(keys[i])) {
                    pre[i] = hit->emb;
                    from_cache[i] = true;
                    ++mp.cached_hits;
                    tok.push_back(hit->tokens);
                    grids.push_back({hit->gh, hit->gw});
                    continue;
                }
            }
            if (!ling32::vision_prepare_file(c, files[i], ims[i], err)) return false;
            tok.push_back(ims[i].tokens());
            grids.push_back({ims[i].gh, ims[i].gw});
        }
        size_t pads = 0, runs = 0;
        bool all_single = true;
        for (size_t i = 0; i < ids_in.size(); ++i)
            if (ids_in[i] == c.image_token) {
                ++pads;
                if (i == 0 || ids_in[i - 1] != c.image_token) ++runs;
                else all_single = false;
            }
        if (runs != files.size()) { err = std::to_string(files.size()) + " pictures for " + std::to_string(runs) + " image placeholders"; return false; }
        bool need_expand = false;
        for (int t : tok) need_expand = need_expand || t != 1;
        if (pads == runs && all_single && need_expand) {
            if (!ling32::vision_expand_pads(c, ids_in, tok, -1, mp.ids, err)) return false;   // no newline after <|vision_end|> (the Qwen processor writes none)
        } else {
            mp.ids = ids_in;
        }
        ling32::MmPositions pos;
        if (!ling32::vision_mrope_positions_qwen(c, mp.ids, grids, pos, err)) return false;
        const int n = static_cast<int>(mp.ids.size());
        if (cells < n) cells = n;
        mp.table.assign(static_cast<size_t>(cells) * 3, 0);
        for (int i = 0; i < cells; ++i)
            for (int a = 0; a < 3; ++a) mp.table[static_cast<size_t>(i) * 3 + a] = i < n ? pos.p[a][static_cast<size_t>(i)] : i + pos.delta;
        mp.D = D;
        mp.tokens = tok;
        size_t total = 0;
        for (int t : tok) total += static_cast<size_t>(t);
        mp.emb.assign(total * static_cast<size_t>(D), 0.0f);
        mp.row.assign(mp.ids.size(), nullptr);
        size_t at = 0, k = 0;
        for (size_t i = 0; i < mp.ids.size();) {
            if (mp.ids[i] != c.image_token) { ++i; continue; }
            std::vector<float> e;
            if (!pre[k].empty()) {
                e = pre[k];
            } else {
                if (!encode_one(ims[k], e, err, mp)) return false;
                if (vcache_max > 0 && key_ok[k] && !from_cache[k]) {
                    cache_store(keys[k], tok[k], grids[k].first, grids[k].second, e, vcache_max);
                }
            }
            if (e.size() != static_cast<size_t>(tok[k]) * D) { err = "the picture reader returned " + std::to_string(e.size() / D) + " rows, expected " + std::to_string(tok[k]); return false; }
            std::copy(e.begin(), e.end(), mp.emb.begin() + static_cast<std::ptrdiff_t>(at * static_cast<size_t>(D)));
            for (int j = 0; j < tok[k]; ++j) mp.row[i + static_cast<size_t>(j)] = mp.emb.data() + (at + static_cast<size_t>(j)) * static_cast<size_t>(D);
            at += static_cast<size_t>(tok[k]);
            i += static_cast<size_t>(tok[k]);
            ++k;
        }
        mp.encode_ms = std::chrono::duration<double, std::milli>(std::chrono::steady_clock::now() - t0).count();
        return true;
    }
    // one picture, no prompt: the rows the tower produces (tests / the cosine gate)
    bool encode_file(const std::string& file, std::vector<float>& out, int& gh, int& gw, std::string& err) {
        ling32::VisionCfg c = cfg_;
        if (o_.max_pixels > 0) c.max_pixels = std::min<int64_t>(c.max_pixels, o_.max_pixels);
        ling32::PreparedImage im;
        if (!ling32::vision_prepare_file(c, file, im, err)) return false;
        gh = im.gh / c.merge;
        gw = im.gw / c.merge;
        MmPrompt dummy;
        return encode_one(im, out, err, dummy);
    }
    const ling32::VisionGpuStats& gpu_stats() const { return gpu_stats_; }

private:
    // strata-vision's record: int32 'SVE1', n, nx, ny, n_embd, then float32 [n][n_embd] (the grid is ny x nx merged tokens = a 2ny x 2nx patch grid)
    static bool load_sve(const std::string& path, std::vector<float>& rows, ling32::PreparedImage& im, std::string& err) {
        std::FILE* f = std::fopen(path.c_str(), "rb");
        if (!f) { err = "cannot read " + path; return false; }
        int32_t h[5];
        bool ok = std::fread(h, sizeof(int32_t), 5, f) == 5 && h[0] == 0x31455653 && h[1] > 0 && h[2] > 0 && h[3] > 0 && static_cast<int64_t>(h[2]) * h[3] == h[1] && h[4] > 0;
        if (ok) {
            rows.resize(static_cast<size_t>(h[1]) * static_cast<size_t>(h[4]));
            ok = std::fread(rows.data(), sizeof(float), rows.size(), f) == rows.size();
        }
        std::fclose(f);
        if (!ok) { err = path + " is not a picture record"; return false; }
        im.gh = 2 * h[3];
        im.gw = 2 * h[2];
        return true;
    }
    bool encode_one(const ling32::PreparedImage& im, std::vector<float>& out, std::string& err, MmPrompt& mp) {
        if (use_gpu_) {
            if (!gpu_) {
                gpu_.reset(new ling32::VisionGpu(o_.file, o_.device, o_.idle_s));
                gpu_->set_on_unload([] { std::fprintf(stderr, "[vision] picture encoder idle: weights freed from the card\n"); });
            }
            std::string gerr;
            if (gpu_->encode(im, out, gerr, nullptr, &gpu_stats_)) return true;
            std::fprintf(stderr, "[vision] the card cannot take this picture (%s); the CPU encoder reads it (slower)\n", gerr.c_str());
        }
        mp.any_cpu = true;
        if (!cpu_) {
            std::unique_ptr<ling32::VisionWeights> w(new ling32::VisionWeights);
            if (!w->load(o_.file, err)) return false;
            cpu_ = std::move(w);
        }
        return ling32::vision_encode_cpu(*cpu_, im, out, err, o_.threads);
    }

    struct ImgKey {
        uint64_t size_bytes = 0;
        uint64_t content_hash = 0;
        int64_t max_pixels = 0;
        int D = 0;
        bool operator==(const ImgKey& o) const {
            return size_bytes == o.size_bytes && content_hash == o.content_hash && max_pixels == o.max_pixels && D == o.D;
        }
    };
    struct CachedImg {
        ImgKey key;
        int tokens = 0;
        int gh = 0;
        int gw = 0;
        std::vector<float> emb;
    };
    static size_t vision_cache_limit() {
        const char* e = std::getenv("STRATA_VISION_CACHE_MAX");
        if (!e || !*e) return 8;   // up to 8 images (~64 MiB host RAM max)
        const int v = std::atoi(e);
        return v <= 0 ? 0 : static_cast<size_t>(std::min(v, 32));
    }
    static bool hash_image_file(const std::string& path, int64_t max_pixels, int D, ImgKey& out) {
        std::FILE* f = std::fopen(path.c_str(), "rb");
        if (!f) return false;
        uint64_t h = 14695981039346656037ull;   // FNV-1a 64-bit over exact file bytes (works across temp filenames)
        uint64_t total = 0;
        uint8_t buf[16384];
        for (;;) {
            const size_t n = std::fread(buf, 1, sizeof(buf), f);
            if (n == 0) break;
            total += n;
            for (size_t i = 0; i < n; ++i) {
                h ^= static_cast<uint64_t>(buf[i]);
                h *= 1099511628211ull;
            }
        }
        const bool ok = !std::ferror(f) && total > 0;
        std::fclose(f);
        if (!ok) return false;
        out.size_bytes = total;
        out.content_hash = h;
        out.max_pixels = max_pixels;
        out.D = D;
        return true;
    }
    const CachedImg* cache_lookup(const ImgKey& k) {
        for (size_t i = 0; i < img_cache_.size(); ++i) {
            if (img_cache_[i].key == k) {
                if (i + 1 != img_cache_.size()) {
                    CachedImg hit = std::move(img_cache_[i]);
                    img_cache_.erase(img_cache_.begin() + static_cast<std::ptrdiff_t>(i));
                    img_cache_.push_back(std::move(hit));
                }
                return &img_cache_.back();
            }
        }
        return nullptr;
    }
    void cache_store(const ImgKey& k, int tokens, int gh, int gw, const std::vector<float>& emb, size_t max_entries) {
        for (size_t i = 0; i < img_cache_.size(); ++i) {
            if (img_cache_[i].key == k) {
                img_cache_.erase(img_cache_.begin() + static_cast<std::ptrdiff_t>(i));
                break;
            }
        }
        CachedImg c;
        c.key = k;
        c.tokens = tokens;
        c.gh = gh;
        c.gw = gw;
        c.emb = emb;
        img_cache_.push_back(std::move(c));
        while (img_cache_.size() > max_entries) img_cache_.pop_front();
    }

    VisionOpts o_;
    ling32::VisionCfg cfg_;
    bool use_gpu_ = true;
    std::unique_ptr<ling32::VisionGpu> gpu_;
    std::unique_ptr<ling32::VisionWeights> cpu_;
    ling32::VisionGpuStats gpu_stats_;
    std::deque<CachedImg> img_cache_;
};

}  // namespace strata::q4lite
