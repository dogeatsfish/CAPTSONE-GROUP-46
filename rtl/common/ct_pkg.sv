//==============================================================================
// ct_pkg
//
// The shared parameters, types and message structs of CommonTrader.
//
// Most blocks import this package, so the widths and bit positions they share
// are defined here once. A change here changes the ports of other blocks, so
// open a pull request and tag their owners.
//
// The structs are packed, and the first field listed is the most significant.
//
// This file has no clock. The package holds only constants and types.
// See TODO.md, "Bigger order book and engine", "Configurable markets and strategy"
// and "Price range".
//==============================================================================

`ifndef COMMONTRADER_INTERFACES_SVH
`define COMMONTRADER_INTERFACES_SVH

package ct_pkg;

  // Clocking
  localparam int  CORE_CLK_HZ     = 225_000_000;  // core domain, from the MMCM
  localparam int  PHY_CLK_HZ      = 125_000_000;  // RGMII domain
  localparam real CORE_PERIOD_NS  = 4.444;        // 1 / CORE_CLK_HZ in ns, rounded

  // Sizes
  localparam int NUM_ASSETS      = 5;     // active order books at once
  localparam int NUM_LEVELS      = 16;    // price levels per side
  localparam int NUM_LIVE_ORDERS = 1024;  // depth of the order reference table
  localparam int MISS_COUNT_W    = 16;    // width of reduce_miss_count

  localparam logic [63:0] INITIAL_CASH = 64'd10_000_000;  // starting cash, in 1/10000 of a dollar

  // Field widths
  localparam int SYMBOL_W     = 8;   // symbol_id, the ITCH Stock Locate, or 255 when it does not fit
  localparam int PRICE_W      = 32;  // a price, in 1/10000 of a dollar
  localparam int QTY_W        = 32;  // a quantity, in shares
  localparam int SIDE_W       = 1;   // side, 0 is bid and 1 is ask
  localparam int TYPE_W       = 2;   // book update message type
  localparam int TIMESTAMP_W  = 16;  // a time in core clock ticks, wraps after about 291 us
  localparam int TICKER_W     = 64;  // 8 ASCII characters, space padded (OUCH)
  localparam int USERREF_W    = 32;  // OUCH UserRefNum

  // Derived widths
  localparam int LEVEL_W      = PRICE_W + QTY_W;                     // one price level
  localparam int ASSET_IDX_W  = $clog2(NUM_ASSETS);                  // an asset index
  localparam int LEVEL_IDX_W  = $clog2(NUM_LEVELS);                  // a level index
  localparam int DEPTH_ADDR_W = ASSET_IDX_W + SIDE_W + LEVEL_IDX_W;  // asset, side, level

  // Side encoding
  localparam logic SIDE_BID = 1'b0;  // buy side
  localparam logic SIDE_ASK = 1'b1;  // sell side

  // Type of a book update message
  typedef enum logic [TYPE_W-1:0] {
    MSG_ADD    = 2'b00,  // add quantity at a price
    MSG_REDUCE = 2'b01,  // subtract quantity at an existing price (cancel, execute or delete)
    MSG_DELETE = 2'b10,  // reserved, the parser never sends it and the book ignores it
    MSG_RSVD   = 2'b11   // reserved, the book ignores it
  } msg_type_e;

  // Type of an outbound OUCH message. Unused, the TX generator sends only Enter Order.
  typedef enum logic [1:0] {
    OUCH_ENTER  = 2'b00,  // type 'O', 47 bytes
    OUCH_CANCEL = 2'b01,  // type 'X', 11 bytes
    OUCH_MODIFY = 2'b10   // type 'M', 12 bytes
  } ouch_type_e;

  // A price level update from the parser to the order book array
  typedef struct packed {
    logic [TIMESTAMP_W-1:0] timestamp;  // [90:75], ingress time from timestamp_counter
    msg_type_e              msg_type;   // [74:73]
    logic                   side;       // [72]
    logic [QTY_W-1:0]       quantity;   // [71:40]
    logic [PRICE_W-1:0]     price;      // [39:8]
    logic [SYMBOL_W-1:0]    symbol_id;  // [7:0]
  } book_update_t;

  localparam int BOOK_UPDATE_W = $bits(book_update_t);  // width of book_update_t

  // An entry of the parser's order reference table, indexed by the low bits of the order reference
  typedef struct packed {
    logic                   valid;      // [73], the order is live
    logic [SYMBOL_W-1:0]    symbol_id;  // [72:65]
    logic                   side;       // [64]
    logic [PRICE_W-1:0]     price;      // [63:32]
    logic [QTY_W-1:0]       shares;     // [31:0], shares left in the order
  } ref_entry_t;

  localparam int REF_ENTRY_W = $bits(ref_entry_t);       // width of ref_entry_t
  localparam int REF_ADDR_W  = $clog2(NUM_LIVE_ORDERS);  // index of an order reference

  // One order book level
  typedef struct packed {
    logic [PRICE_W-1:0] price;     // [63:32]
    logic [QTY_W-1:0]   quantity;  // [31:0]
  } level_t;

  // A trade from the alpha engine through the risk gateway to the TX generator
  typedef struct packed {
    logic [TIMESTAMP_W-1:0] timestamp;  // [143:128], ingress time of the update, for the latency
    logic [TICKER_W-1:0]    ticker;     // [127:64], ASCII, space padded
    logic [QTY_W-1:0]       quantity;   // [63:32]
    logic [PRICE_W-1:0]     price;      // [31:0]
  } trade_t;

  localparam int TRADE_W = $bits(trade_t);  // width of trade_t

  // Trade direction, carried on AXI-Stream tuser
  localparam logic DIR_SELL = 1'b0;  // sell
  localparam logic DIR_BUY  = 1'b1;  // buy

  // The position of one asset, money in 1/10000 of a dollar
  typedef struct packed {
    logic signed [31:0] net_position;          // positive for long, negative for short
    logic signed [63:0] total_position_value;  // cost basis of the current position
    logic signed [31:0] target_position;       // fixed at 0 for now
    logic signed [63:0] realized_pnl;          // profit and loss of closed trades
    logic [31:0]        avg_entry_price;       // from the multi-cycle divider
  } asset_state_t;

  // The position of every asset and the cash
  typedef struct packed {
    asset_state_t [NUM_ASSETS-1:0] assets;          // one entry per asset
    logic signed [63:0]            available_cash;  // starting cash minus buys plus sells
  } portfolio_state_t;

endpackage : ct_pkg

`endif // COMMONTRADER_INTERFACES_SVH
