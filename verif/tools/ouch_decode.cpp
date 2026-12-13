//==============================================================================
// ouch_decode -- decode the board_mirror capture the way the software would
//
//   ouch_decode <capture.txt>
//
// Reads the capture written by verif/tb/top/commontrader_board_mirror_tb.sv (one
// frame per line: "<last ITCH frame index> <hex bytes from preamble to FCS>",
// '#' lines are comments) and prints one line per OUCH order in the format of
// verif/board_mirror/golden.txt.
//
// The OUCH bytes are decoded by the software's own code,
// sw/engine/network/src/protocol.cpp (compiled in read-only), following
// OnlineSimulation::ouch_udp_loop() in sw/engine/runner/src/online_simulation.cpp:
// frame length from protocol::ouch_frame_len(first byte), datagrams shorter
// than that are dropped, trailing bytes (the FS-12 latency telemetry) ignored,
// then protocol::from_ouch().
//
// Before that it checks what the host NIC and kernel would check before
// handing the datagram to the software's socket: FCS, EtherType IPv4, IPv4
// header checksum, protocol UDP, destination 192.168.0.2:50001
// (OnlineConfig::ouch_port).
//
// Exit status: 0 if every frame decoded, 1 if any frame was rejected (each
// rejection is printed as a "REJECTED" line, so it also shows up as a golden
// mismatch), 2 on a usage or file error.
//==============================================================================

#include "protocol.h"

#include <cmath>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <fstream>
#include <iostream>
#include <sstream>
#include <string>
#include <vector>

namespace {

constexpr uint32_t HOST_IP   = 0xC0A80002;   // 192.168.0.2
constexpr uint16_t OUCH_PORT = 50001;        // OnlineConfig::ouch_port

uint32_t crc32_8023(const uint8_t* p, size_t n) {
    uint32_t c = 0xFFFFFFFFu;
    for (size_t i = 0; i < n; ++i) {
        c ^= p[i];
        for (int b = 0; b < 8; ++b) c = (c & 1) ? (c >> 1) ^ 0xEDB88320u : (c >> 1);
    }
    return ~c;
}

uint16_t be16(const uint8_t* p) { return static_cast<uint16_t>((p[0] << 8) | p[1]); }
uint32_t be32(const uint8_t* p) {
    return (static_cast<uint32_t>(p[0]) << 24) | (static_cast<uint32_t>(p[1]) << 16) |
           (static_cast<uint32_t>(p[2]) << 8) | p[3];
}

// Returns "" if the frame decodes, otherwise the reason it was rejected.
std::string decode(int in_idx, const std::vector<uint8_t>& raw, std::string& line) {
    // Preamble and SFD
    size_t i = 0;
    while (i < raw.size() && raw[i] == 0x55) ++i;
    if (i != 7 || i >= raw.size() || raw[i] != 0xD5) return "bad preamble/SFD";
    const std::vector<uint8_t> f(raw.begin() + static_cast<long>(i) + 1, raw.end());

    if (f.size() < 64) return "runt frame";
    const uint32_t fcs = static_cast<uint32_t>(f[f.size() - 4]) |
                         (static_cast<uint32_t>(f[f.size() - 3]) << 8) |
                         (static_cast<uint32_t>(f[f.size() - 2]) << 16) |
                         (static_cast<uint32_t>(f[f.size() - 1]) << 24);
    if (crc32_8023(f.data(), f.size() - 4) != fcs) return "FCS mismatch";
    if (be16(&f[12]) != 0x0800) return "not IPv4";

    const uint8_t* ip = &f[14];
    if ((ip[0] >> 4) != 4) return "IP version";
    const size_t ihl = static_cast<size_t>(ip[0] & 0x0F) * 4;
    if (ihl < 20 || 14 + ihl + 8 > f.size() - 4) return "IP header length";
    uint32_t s = 0;
    for (size_t k = 0; k < ihl; k += 2) s += be16(ip + k);
    while (s >> 16) s = (s & 0xFFFF) + (s >> 16);
    if (s != 0xFFFF) return "IP header checksum";
    if (ip[9] != 17) return "not UDP";
    if (be32(ip + 16) != HOST_IP) return "IP destination is not the host";

    const uint8_t* udp = ip + ihl;
    if (be16(udp + 2) != OUCH_PORT) return "UDP destination port is not 50001";
    const size_t udp_len = be16(udp + 4);
    if (udp_len < 8 || 14 + ihl + udp_len > f.size() - 4) return "UDP length";
    const uint8_t* buf = udp + 8;
    const size_t n = udp_len - 8;

    // OnlineSimulation::ouch_udp_loop()
    if (n == 0) return "empty datagram";
    const size_t frame_len = protocol::ouch_frame_len(buf[0]);
    if (frame_len == 0 || n < frame_len) return "unknown OUCH type or short datagram";
    protocol::OuchMessage msg;
    if (!protocol::from_ouch(buf, frame_len, msg)) return "from_ouch() rejected it";
    if (msg.msg_type != protocol::OUCH_ENTER) return "not an Enter Order";

    const long long px = std::llround(msg.price * protocol::PRICE_SCALE);
    char out[160];
    std::snprintf(out, sizeof out, "in=%d O ref=%llu side=%c qty=%lld sym=%s px=%lld.%04lld",
                  in_idx, static_cast<unsigned long long>(msg.order_id), msg.side,
                  std::llround(msg.size), msg.ticker.c_str(), px / 10000, px % 10000);
    line = out;
    return "";
}

} // namespace

int main(int argc, char** argv) {
    if (argc != 2) {
        std::fprintf(stderr, "usage: ouch_decode <capture.txt>\n");
        return 2;
    }
    std::ifstream in(argv[1]);
    if (!in) { std::perror(argv[1]); return 2; }

    std::string text;
    int n_ok = 0, n_bad = 0;
    while (std::getline(in, text)) {
        if (!text.empty() && text.back() == '\r') text.pop_back();
        if (text.empty() || text[0] == '#') continue;
        std::istringstream ss(text);
        int in_idx = 0;
        std::string hex;
        if (!(ss >> in_idx >> hex) || hex.size() % 2 != 0) {
            std::printf("REJECTED malformed capture line\n");
            ++n_bad;
            continue;
        }
        std::vector<uint8_t> raw;
        for (size_t k = 0; k < hex.size(); k += 2)
            raw.push_back(static_cast<uint8_t>(std::strtoul(hex.substr(k, 2).c_str(), nullptr, 16)));
        std::string line;
        const std::string why = decode(in_idx, raw, line);
        if (why.empty()) {
            std::printf("%s\n", line.c_str());
            ++n_ok;
        } else {
            std::printf("in=%d REJECTED %s\n", in_idx, why.c_str());
            ++n_bad;
        }
    }
    std::fprintf(stderr, "ouch_decode: %d orders decoded, %d rejected\n", n_ok, n_bad);
    return n_bad == 0 ? 0 : 1;
}
