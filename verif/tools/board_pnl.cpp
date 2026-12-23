//==============================================================================
// board_pnl -- what the board's orders would have earned, in the software's book
//
//   board_pnl <mbo.bin> <decoded_orders.txt> [--skip K] [--count N] [--verbose]
//
// Takes the OUCH orders the board_mirror bench captured (decoded_orders.txt is the
// output of ouch_decode, the format of verif/board_mirror/golden.txt) and fills them in
// the software's own order book, with the arithmetic of the online run. It prints the
// fills, the position and the profit. --skip and --count pick the same records of
// <mbo.bin> that itch_dump used for the stimulus (default skip 0, the whole file).
//
// Frame index mapping. "in=k" is the index of the last ITCH frame sent before the order
// started. Records that protocol::to_itch() does not know are not sent, so they get no
// frame index, exactly as in itch_dump. The order is applied right after the record that
// went out as frame k.
//
// Three variants run side by side, each with its own book and account.
//   book fills only  what process_add() matched is a fill, the rest keeps resting. Later
//                    board orders can hit it, and the account books only the side that hits.
//   auto-fill        the service default (ONLINE_AUTO_FILL = 1), what the UI shows. The
//                    resting remainder is cancelled and counted as filled at the order's
//                    limit price, so the board can sell to the same bid again and again.
//   rest cancelled   what process_add() matched is a fill, the rest is cancelled. Each quote
//                    is used once and the board never meets itself. Closest to a market.
//
// Mirrors sw/engine/runner/src/online_simulation.cpp
//   apply_market_event  'A' is process_add of a non-synthetic order, then the mark
//                       tracker. 'X' is process_reduce.
//   note_market_quote   copied below, it is a private member
//   market_mid          copied below, it is a private member
//   finalize_auto_fill  the auto-fill variant
//   apply_ouch_order    process_add of the order, fill_report, Account::apply_fill
//                       with zero fees
// The order itself is built as protocol::ouch_to_order() does (is_synthetic = true).
//
// Limits
//   - The order is assumed to arrive before the next record. That holds at the
//     software's pacing, where records are milliseconds or more apart.
//   - The market data never reacts to the board's orders.
//   - Fees are zero.
//   - A board ref equal to a feed order id is a collision, as in the software. The tool
//     warns about it. A self-trade is a fill against a board order whose rest stayed in
//     the book. If a feed order with the same id were still resting, a fill against it
//     would count as a self-trade too.
//   - ouch_decode prints only Enter Order lines, so a cancel line is not accepted.
//
// Build: verif/tools/board_mirror.py pnl. It links this file with orderbook.cpp,
// account.cpp and protocol.cpp, read-only from sw/engine.
//==============================================================================

#include "account.h"
#include "common.h"
#include "feed.h"
#include "orderbook.h"
#include "protocol.h"

#include <algorithm>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <set>
#include <string>
#include <vector>

namespace {

struct BoardOrder {
    int      in;     // index of the last ITCH frame sent before the order
    uint64_t ref;
    char     side;
    double   qty;
    double   px;
};

// What happens to the part of a board order the book did not fill
enum class Rest {
    Keep,     // stays in the book, as the engine does with auto-fill off
    Cancel,   // is cancelled, so each quote is used once and the board never meets itself
    Fill      // is filled at the order's own price, the service default (auto-fill)
};

// One variant of the run, its own book and account.
struct Variant {
    explicit Variant(Rest r) : rest(r) {}

    Rest              rest;
    OrderBook         book;
    Account           account;
    long              full = 0;
    long              partial = 0;
    long              none = 0;
    double            filled_shares = 0.0;
    long              self_trades = 0;       // fills against an earlier board order
    std::set<uint64_t> board_resting;        // board orders whose unfilled rest stayed in the book
};

// Mark price tracker, a copy of OnlineSimulation::note_market_quote and market_mid.
struct Mark {
    double bid = 0.0;
    double ask = 0.0;

    double mid() const {
        if (bid > 0.0 && ask > 0.0) return 0.5 * (bid + ask);
        if (bid > 0.0) return bid;
        if (ask > 0.0) return ask;
        return 0.0;
    }

    void note(char side, double price) {
        if (price <= 0.0) return;
        constexpr double MAX_STUB_RATIO = 5.0;   // drops stub quotes far from the mid
        const double ref = mid();
        if (ref > 0.0 && (price > ref * MAX_STUB_RATIO || price < ref / MAX_STUB_RATIO)) return;
        if (side == 'B') bid = price;
        else if (side == 'S') ask = price;
    }
};

[[noreturn]] void usage() {
    std::fprintf(stderr,
        "usage: board_pnl <mbo.bin> <decoded_orders.txt> [--skip K] [--count N] [--verbose]\n"
        "  --skip K    records to skip first, as in itch_dump (default 0)\n"
        "  --count N   records to replay, as in itch_dump (default the whole file)\n"
        "  --verbose   print one line per order\n");
    std::exit(2);
}

// Reads the ouch_decode output. Exits with a message on a line it cannot parse.
std::vector<BoardOrder> read_orders(const char* path) {
    std::vector<BoardOrder> orders;
    FILE* f = std::fopen(path, "r");
    if (!f) { std::perror(path); std::exit(1); }
    char line[512];
    int line_no = 0;
    while (std::fgets(line, sizeof line, f)) {
        ++line_no;
        std::string s(line);
        while (!s.empty() && (s.back() == '\n' || s.back() == '\r')) s.pop_back();
        if (s.empty() || s[0] == '#') continue;
        BoardOrder o{};
        unsigned long long ref = 0;
        char sym[32];
        if (std::sscanf(s.c_str(), "in=%d O ref=%llu side=%c qty=%lf sym=%31s px=%lf",
                        &o.in, &ref, &o.side, &o.qty, sym, &o.px) != 6 ||
            (o.side != 'B' && o.side != 'S') || o.in < 0) {
            std::fprintf(stderr, "error: %s line %d is not an order line: %s\n", path, line_no, s.c_str());
            std::exit(1);
        }
        o.ref = ref;
        orders.push_back(o);
    }
    std::fclose(f);
    std::stable_sort(orders.begin(), orders.end(),
                     [](const BoardOrder& a, const BoardOrder& b) { return a.in < b.in; });
    return orders;
}

// Adds one board order to a variant. Returns the fill the account booked.
FillReport send_order(Variant& v, const BoardOrder& b, uint64_t ts) {
    Order order{b.ref, b.px, b.qty, b.side, true};   // protocol::ouch_to_order
    const BookEvents events = v.book.process_add(order, ts);
    FillReport fill = fill_report(events);
    for (const BookEvent& e : events) {
        if (e.type == BookEventType::Trade && v.board_resting.count(e.contra_order_id)) ++v.self_trades;
    }
    if (order.size <= 0.0) {
        // filled in full, nothing left to handle
    } else if (v.rest == Rest::Keep) {
        v.board_resting.insert(b.ref);
    } else if (v.rest == Rest::Cancel) {
        v.book.process_cancel(order.order_id, ts);
    } else {                                         // OnlineSimulation::finalize_auto_fill
        const double remaining = order.size;
        v.book.process_cancel(order.order_id, ts);
        const double prior_notional = fill.avg_fill_price * fill.filled_size;
        fill.filled_size += remaining;
        fill.avg_fill_price = (prior_notional + order.price * remaining) / fill.filled_size;
    }
    if (fill.filled_size > 0.0) {
        v.account.apply_fill(ts, b.ref, b.side, 'T', fill.avg_fill_price, fill.filled_size, FeeSchedule{});
    }
    if (fill.filled_size >= b.qty) ++v.full;
    else if (fill.filled_size > 0.0) ++v.partial;
    else ++v.none;
    v.filled_shares += fill.filled_size;
    return fill;
}

void summary(const char* title, const Variant& v, bool show_self, size_t n_orders, double sent, double mark) {
    std::printf("\n%s\n", title);
    std::printf("  orders              %zu\n", n_orders);
    std::printf("  fully filled        %ld\n", v.full);
    std::printf("  partly filled       %ld\n", v.partial);
    std::printf("  not filled          %ld\n", v.none);
    std::printf("  shares sent         %.0f\n", sent);
    std::printf("  shares filled       %.0f\n", v.filled_shares);
    if (show_self) std::printf("  self-trade fills    %ld\n", v.self_trades);
    std::printf("  final position      %+.0f\n", v.account.position());
    std::printf("  average entry       %.4f\n", v.account.avg_entry_price());
    std::printf("  realized            %+.2f\n", v.account.realized_pnl());
    std::printf("  unrealized          %+.2f\n", v.account.unrealized_pnl(mark));
    std::printf("  mark price          %.4f\n", mark);
    std::printf("  net                 %+.2f\n", v.account.net_pnl(mark));
}

} // namespace

int main(int argc, char** argv) {
    if (argc < 3) usage();
    const char* bin_path = argv[1];
    const char* ord_path = argv[2];
    long skip = 0;
    long count = -1;
    bool verbose = false;
    for (int i = 3; i < argc; ++i) {
        const std::string a = argv[i];
        if (a == "--verbose") verbose = true;
        else if (a == "--skip" && i + 1 < argc) skip = std::atol(argv[++i]);
        else if (a == "--count" && i + 1 < argc) count = std::atol(argv[++i]);
        else usage();
    }
    if (skip < 0 || count == 0) usage();

    const std::vector<BoardOrder> orders = read_orders(ord_path);

    FILE* in = std::fopen(bin_path, "rb");
    if (!in) { std::perror(bin_path); return 1; }

    Variant book_only{Rest::Keep};
    Variant autofill{Rest::Fill};
    Variant one_use{Rest::Cancel};
    Mark mark;
    double sent = 0.0;
    for (const BoardOrder& b : orders) sent += b.qty;

    size_t next = 0;               // next board order to apply
    long idx = 0;                  // record index in the file
    long replayed = 0;             // records selected
    long frame = -1;               // index of the last frame sent
    long n_unsent = 0;             // selected records without a frame
    long collisions = 0;           // board refs equal to a feed order id
    std::set<uint64_t> feed_ids;
    MBORecord rec;
    if (verbose) std::printf("%-5s %-6s %s %5s %8s  %-17s  %-18s  %-18s  %-18s\n", "in", "ref", "S", "qty", "price",
                             "top bid x ask", "book fill", "auto-fill", "rest cancelled");
    while ((count < 0 || replayed < count) && std::fread(&rec, sizeof rec, 1, in) == 1) {
        if (idx++ < skip) continue;
        ++replayed;
        feed_ids.insert(rec.order_id);

        // Market event, as OnlineSimulation::apply_market_event.
        const uint64_t ts = rec.timestamp_ns;
        for (Variant* v : {&book_only, &autofill, &one_use}) {
            if (rec.message_type == protocol::ITCH_ADD) {
                Order mkt{rec.order_id, rec.price, rec.size, rec.side, false};
                v->book.process_add(mkt, ts);
            } else if (rec.message_type == protocol::ITCH_CANCEL) {
                v->book.process_reduce(rec.order_id, rec.size, ts, rec.side);
            }
        }
        if (rec.message_type == protocol::ITCH_ADD) mark.note(rec.side, rec.price);

        // Frame index, counted as itch_dump does.
        if (protocol::to_itch(rec, 1).empty()) { ++n_unsent; continue; }
        ++frame;

        while (next < orders.size() && orders[next].in <= frame) {
            const BoardOrder& b = orders[next++];
            if (feed_ids.count(b.ref)) ++collisions;
            const L1State l1 = book_only.book.get_l1_state();
            const FillReport fa = send_order(book_only, b, ts);
            const FillReport fb = send_order(autofill, b, ts);
            const FillReport fc = send_order(one_use, b, ts);
            if (verbose) {
                std::printf("%-5d %-6llu %c %5.0f %8.4f  %8.4f x %-7.4f  %4.0f @ %-11.4f  %4.0f @ %-11.4f  %4.0f @ %-11.4f\n",
                            b.in, static_cast<unsigned long long>(b.ref), b.side, b.qty, b.px,
                            l1.best_bid, l1.best_ask, fa.filled_size, fa.avg_fill_price,
                            fb.filled_size, fb.avg_fill_price, fc.filled_size, fc.avg_fill_price);
            }
        }
    }
    std::fclose(in);
    if (replayed == 0) { std::fprintf(stderr, "error: no records read from %s\n", bin_path); return 1; }
    if (next < orders.size()) {
        std::fprintf(stderr, "error: order %zu has in=%d but only %ld frames were replayed\n",
                     next + 1, orders[next].in, frame + 1);
        return 1;
    }

    const double m = mark.mid();
    std::printf("board_pnl: %ld records replayed (skip %ld), %ld frames, %ld not sent, %zu board orders\n",
                replayed, skip, frame + 1, n_unsent, orders.size());
    if (collisions > 0) {
        std::printf("warning: %ld board refs equal a feed order id seen before the order\n", collisions);
    }
    summary("book fills only (the unfilled rest keeps resting)", book_only, true, orders.size(), sent, m);
    summary("auto-fill (the rest is filled at the limit price)", autofill, false, orders.size(), sent, m);
    summary("book fills, the rest cancelled (each quote used once)", one_use, false, orders.size(), sent, m);
    return 0;
}
