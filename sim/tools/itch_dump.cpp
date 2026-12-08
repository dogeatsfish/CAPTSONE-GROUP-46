//==============================================================================
// itch_dump -- the ITCH frames the software sends to the board, as replay hex
//
//   itch_dump <mbo.bin> <out_prefix> [--count N] [--skip K] [--scale S]
//             [--max-gap-us G]
//
// Builds the stimulus for the board_mirror bench (tb/top/commontrader_board_mirror_tb.sv).
// The ITCH and MoldUDP64 bytes come from the software's own encoder,
// sw/engine/network/src/protocol.cpp (compiled in read-only, never copied), and
// the framing follows OnlineSimulation::broadcast_itch() and run() in
// sw/engine/runner/src/online_simulation.cpp:
//   - one ITCH message per UDP datagram, protocol::to_itch(rec, stock_locate)
//   - stock_locate 1 (OnlineConfig default), MoldUDP64 session "" (ten zero
//     bytes), sequence number 1, 2, 3, ... per datagram sent
//   - records whose type to_itch() does not know are not sent, but their time
//     still counts towards the pacing gap
//   - pacing: the SW sleeps (timestamp delta x SCALE) before each record
//
// The kernel adds the headers the SW does not write. They are built here the
// way Linux sends a UDP datagram: Ethernet II, IPv4 with DF set, TTL 64 and an
// incrementing Identification, UDP with its checksum. Source MAC/IP/port are
// the host's; the addresses match docs/connection-test.md.
//
// Outputs (the formats commontrader_replay_tb already reads with $readmemh):
//   <out_prefix>frames.hex  one byte per line, all frames back to back, from the
//                           destination MAC through the FCS (no preamble/SFD)
//   <out_prefix>lens.hex    one frame length per line (4 hex digits)
//   <out_prefix>gaps.hex    one 64-bit word per frame (16 hex digits):
//                             [63:32] the SW's gap before this frame in RGMII
//                                     cycles (8 ns), saturated at 2^32-1
//                             [31:0]  the gap the bench idles: the SW gap
//                                     capped at --max-gap-us, at least the
//                                     12-byte IFG
//   <out_prefix>meta.txt    summary: source, counts, pacing, capped gaps
//
// Pacing in simulation: at SCALE 1.0 the SW's gaps are seconds long, and a
// second of full-chip simulation takes hours. --max-gap-us caps each gap; the
// number of capped gaps goes into meta.txt. The bench uses the uncapped value to
// stretch a capped gap until the risk gateway's token bucket has refilled (see
// the bench header).
//
// Build: sim/tools/board_mirror.sh (g++ is not in Git Bash, so on Windows the
// script compiles in WSL). It links this file with protocol.cpp, include paths
// sw/engine/network/include and sw/engine/shared/include.
//==============================================================================

#include "protocol.h"
#include "feed.h"

#include <cmath>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <string>
#include <vector>

namespace {

// Addresses (docs/connection-test.md, setup/net_setup.sh, tx_mac_core.sv).
constexpr uint8_t  FPGA_MAC[6] = {0x00, 0x0A, 0x35, 0x01, 0x02, 0x03};
constexpr uint8_t  HOST_MAC[6] = {0x8C, 0x51, 0x09, 0x20, 0x8A, 0x75}; // top DST_MAC default
constexpr uint32_t HOST_IP     = 0xC0A80002;   // 192.168.0.2
constexpr uint32_t FPGA_IP     = 0xC0A80001;   // 192.168.0.1
constexpr uint16_t HOST_PORT   = 40000;        // stands in for the kernel's ephemeral port
constexpr uint16_t ITCH_PORT   = 50001;        // OnlineConfig::itch_port, parser ITCH_UDP_PORT
constexpr uint16_t STOCK_LOCATE = 1;           // OnlineConfig::stock_locate

constexpr double   RGMII_NS    = 8.0;          // one byte per 125 MHz cycle
constexpr uint32_t MIN_IFG     = 12;           // IEEE 802.3 inter-frame gap, bytes

void put16(std::vector<uint8_t>& v, uint16_t x) {
    v.push_back(static_cast<uint8_t>(x >> 8));
    v.push_back(static_cast<uint8_t>(x));
}

void put32(std::vector<uint8_t>& v, uint32_t x) {
    put16(v, static_cast<uint16_t>(x >> 16));
    put16(v, static_cast<uint16_t>(x));
}

uint32_t csum_add(uint32_t s, const uint8_t* p, size_t n) {
    for (size_t i = 0; i + 1 < n; i += 2) s += (static_cast<uint32_t>(p[i]) << 8) | p[i + 1];
    if (n & 1) s += static_cast<uint32_t>(p[n - 1]) << 8;
    return s;
}

uint16_t csum_fold(uint32_t s) {
    while (s >> 16) s = (s & 0xFFFF) + (s >> 16);
    return static_cast<uint16_t>(~s);
}

uint32_t crc32_8023(const uint8_t* p, size_t n) {
    uint32_t c = 0xFFFFFFFFu;
    for (size_t i = 0; i < n; ++i) {
        c ^= p[i];
        for (int b = 0; b < 8; ++b) c = (c & 1) ? (c >> 1) ^ 0xEDB88320u : (c >> 1);
    }
    return ~c;
}

// Ethernet II + IPv4 + UDP around one MoldUDP64 payload, FCS appended.
std::vector<uint8_t> frame_of(const std::vector<uint8_t>& payload, uint16_t ip_id) {
    std::vector<uint8_t> f;
    f.insert(f.end(), FPGA_MAC, FPGA_MAC + 6);
    f.insert(f.end(), HOST_MAC, HOST_MAC + 6);
    put16(f, 0x0800);

    const size_t ip_off  = f.size();
    const uint16_t udp_len = static_cast<uint16_t>(8 + payload.size());
    f.push_back(0x45);                         // IPv4, IHL 5
    f.push_back(0x00);                         // DSCP/ECN
    put16(f, static_cast<uint16_t>(20 + udp_len));
    put16(f, ip_id);
    put16(f, 0x4000);                          // DF, offset 0
    f.push_back(64);                           // TTL
    f.push_back(17);                           // UDP
    put16(f, 0);                               // header checksum, filled below
    put32(f, HOST_IP);
    put32(f, FPGA_IP);
    const uint16_t ip_csum = csum_fold(csum_add(0, &f[ip_off], 20));
    f[ip_off + 10] = static_cast<uint8_t>(ip_csum >> 8);
    f[ip_off + 11] = static_cast<uint8_t>(ip_csum);

    const size_t udp_off = f.size();
    put16(f, HOST_PORT);
    put16(f, ITCH_PORT);
    put16(f, udp_len);
    put16(f, 0);                               // checksum, filled below
    f.insert(f.end(), payload.begin(), payload.end());

    uint32_t s = 0;
    s += HOST_IP >> 16; s += HOST_IP & 0xFFFF;
    s += FPGA_IP >> 16; s += FPGA_IP & 0xFFFF;
    s += 17;
    s += udp_len;
    uint16_t udp_csum = csum_fold(csum_add(s, &f[udp_off], udp_len));
    if (udp_csum == 0) udp_csum = 0xFFFF;      // RFC 768: 0 means "no checksum"
    f[udp_off + 6] = static_cast<uint8_t>(udp_csum >> 8);
    f[udp_off + 7] = static_cast<uint8_t>(udp_csum);

    while (f.size() < 60) f.push_back(0);      // Ethernet minimum (never hit here)
    const uint32_t fcs = crc32_8023(f.data(), f.size());
    for (int i = 0; i < 4; ++i) f.push_back(static_cast<uint8_t>(fcs >> (8 * i)));
    return f;
}

[[noreturn]] void usage() {
    std::fprintf(stderr,
        "usage: itch_dump <mbo.bin> <out_prefix> [--count N] [--skip K] [--scale S] [--max-gap-us G]\n"
        "  --count N       records to read (default 60)\n"
        "  --skip K        records to skip first (default 0)\n"
        "  --scale S       SW pacing factor, as in `make run SCALE=` (default 1.0)\n"
        "  --max-gap-us G  cap on one inter-frame gap in microseconds (default 50)\n");
    std::exit(2);
}

} // namespace

int main(int argc, char** argv) {
    if (argc < 3) usage();
    const std::string in_path = argv[1];
    const std::string prefix  = argv[2];
    long   count      = 60;
    long   skip       = 0;
    double scale      = 1.0;
    double max_gap_us = 50.0;
    for (int i = 3; i < argc; ++i) {
        const std::string a = argv[i];
        if (i + 1 >= argc) usage();
        if      (a == "--count")      count      = std::atol(argv[++i]);
        else if (a == "--skip")       skip       = std::atol(argv[++i]);
        else if (a == "--scale")      scale      = std::atof(argv[++i]);
        else if (a == "--max-gap-us") max_gap_us = std::atof(argv[++i]);
        else usage();
    }
    if (count <= 0 || skip < 0 || scale < 0.0 || max_gap_us <= 0.0) usage();

    FILE* in = std::fopen(in_path.c_str(), "rb");
    if (!in) { std::perror(in_path.c_str()); return 1; }
    std::vector<MBORecord> recs;
    MBORecord r;
    long idx = 0;
    while (static_cast<long>(recs.size()) < count && std::fread(&r, sizeof r, 1, in) == 1) {
        if (idx++ >= skip) recs.push_back(r);
    }
    std::fclose(in);
    if (recs.empty()) { std::fprintf(stderr, "no records read from %s\n", in_path.c_str()); return 1; }

    const std::string p_frames = prefix + "frames.hex";
    const std::string p_lens   = prefix + "lens.hex";
    const std::string p_gaps   = prefix + "gaps.hex";
    const std::string p_meta   = prefix + "meta.txt";
    FILE* ff = std::fopen(p_frames.c_str(), "w");
    FILE* fl = std::fopen(p_lens.c_str(), "w");
    FILE* fg = std::fopen(p_gaps.c_str(), "w");
    if (!ff || !fl || !fg) { std::perror("open output"); return 1; }

    const uint32_t max_gap_cyc = static_cast<uint32_t>(std::llround(max_gap_us * 1000.0 / RGMII_NS));
    uint64_t seq = 1;                          // OnlineSimulation::itch_seq_num_ starts at 1
    uint16_t ip_id = 0;
    long n_add = 0, n_cancel = 0, n_skipped = 0, n_capped = 0, n_frames = 0;
    double pending_ns = 0.0;                   // SW sleep time since the last sent frame
    double sw_ns = 0.0;                        // total SW pacing time
    uint64_t sim_cyc = 0;                      // total idle cycles written to gaps.hex
    uint64_t bytes = 0;
    bool have_prev = false;
    uint64_t prev_ts = 0;

    for (const MBORecord& rec : recs) {
        // online_simulation.cpp run(): sleep (gap * scale) when the timestamp moves forward.
        if (have_prev && rec.timestamp_ns > prev_ts && scale > 0.0) {
            const double d = static_cast<double>(rec.timestamp_ns - prev_ts) * scale;
            pending_ns += d;
            sw_ns += d;
        }
        prev_ts = rec.timestamp_ns;
        have_prev = true;

        const std::vector<uint8_t> itch = protocol::to_itch(rec, STOCK_LOCATE);
        if (itch.empty()) { ++n_skipped; continue; }   // broadcast_itch() drops it
        if (rec.message_type == protocol::ITCH_ADD) ++n_add; else ++n_cancel;

        const std::vector<uint8_t> mold = protocol::to_moldudp64({itch}, seq++, "");
        const std::vector<uint8_t> f = frame_of(mold, ip_id++);

        const double sw_cyc = pending_ns / RGMII_NS;
        const uint64_t sw_gap = sw_cyc >= 4294967295.0 ? 0xFFFFFFFFull
                                                       : static_cast<uint64_t>(std::llround(sw_cyc));
        uint64_t gap = sw_gap;
        if (gap < MIN_IFG) gap = MIN_IFG;
        if (gap > max_gap_cyc) { gap = max_gap_cyc; ++n_capped; }
        pending_ns = 0.0;
        sim_cyc += gap;

        for (uint8_t b : f) std::fprintf(ff, "%02x\n", b);
        std::fprintf(fl, "%04zx\n", f.size());
        std::fprintf(fg, "%08llx%08llx\n", static_cast<unsigned long long>(sw_gap),
                     static_cast<unsigned long long>(gap));
        bytes += f.size();
        ++n_frames;
    }
    std::fclose(ff);
    std::fclose(fl);
    std::fclose(fg);

    FILE* fm = std::fopen(p_meta.c_str(), "w");
    if (!fm) { std::perror(p_meta.c_str()); return 1; }
    std::fprintf(fm,
        "generator       : sim/tools/itch_dump.cpp (sw/engine/network/src/protocol.cpp)\n"
        "source          : %s\n"
        "records         : %zu (skip %ld)\n"
        "  ITCH Add      : %ld\n"
        "  ITCH Cancel   : %ld\n"
        "  not sent      : %ld\n"
        "frames          : %ld, %llu bytes\n"
        "stock locate    : %u, session \"\", sequence 1..%llu\n"
        "addresses       : 192.168.0.2:%u -> 192.168.0.1:%u\n"
        "pacing scale    : %g\n"
        "SW pacing total : %.3f ms\n"
        "gap cap         : %g us, %ld of %ld gaps capped\n"
        "sim idle total  : %.3f ms before token-bucket stretching\n",
        in_path.c_str(), recs.size(), skip, n_add, n_cancel, n_skipped,
        n_frames, static_cast<unsigned long long>(bytes),
        STOCK_LOCATE, static_cast<unsigned long long>(seq - 1),
        HOST_PORT, ITCH_PORT, scale, sw_ns / 1e6, max_gap_us, n_capped, n_frames,
        static_cast<double>(sim_cyc) * RGMII_NS / 1e6);
    std::fclose(fm);
    std::printf("itch_dump: %ld frames -> %s{frames,lens,gaps}.hex, %ld gaps capped at %g us\n",
                n_frames, prefix.c_str(), n_capped, max_gap_us);
    return 0;
}
