# SystemVerilog style for `rtl/` and `verif/tb/`

The goal is code a student can read top to bottom and understand quickly. Every rule below serves that. The rules are based on the [lowRISC Verilog coding style guide](https://github.com/lowRISC/style-guides/blob/master/VerilogCodingStyle.md), with the few changes listed in "Where we differ from lowRISC".

The reference example is [`rtl/order_book/order_book_array.sv`](rtl/order_book/order_book_array.sv). When in doubt, do what it does. If this guide and that file seem to disagree, copy the file, then fix the guide.

The formatting rules always apply, because files that look the same are easier to read. A few numbers are guides, not rules. They are the line length, the header length and the length of a comment, and each is marked (Guide). Go over a guide when the result reads better, and keep it reasonable.

## 1. Module layout

Every module is laid out in this order.

1. the file header (section 2)
2. the port list, in groups with a heading each (clock and reset need none)
3. types (`typedef enum`, `typedef struct`)
4. localparams, and the input viewed as a struct (`incoming`)
5. storage arrays, with their initial values
6. registers, grouped by the state that sets them, with their `_d` signals
7. the combinational logic, one `always_comb` per step, in state order, each with the signals only it drives declared just above it
8. the state machine
9. other sequential blocks (a write-back, a registered reset, a read port), each with the signals only it uses declared just above it
10. output assignments

## 2. The file header

Every file starts with one header block. It is the only framed comment in the file. Guide, about 25 lines.

```systemverilog
//==============================================================================
// <module_name>
//
// <What it does, in one sentence.>
//
// <What it does, in a few more short sentences.>
//
// The logic relies on <N> rules.
//   <A rule the code depends on, one per line, an indented second line if needed.>
//
// <How it works, in two or three sentences.>
//
// Clock is <clock>. <Latency or throughput in cycles.>
// <Any input that is dropped or handled specially.>
// See TODO.md, "<title of a TODO item that concerns this module>".
//==============================================================================
```

It says, in this order:

1. the module name
2. what the module does
3. any rule the logic depends on (sort order, no gaps, what "up" means)
4. how it works
5. the clock, the latency or throughput in cycles, and any special input
6. the TODO items that concern it, cited by title, never by number

## 3. Comments

Short comments that a reader takes in at a glance. The file should read top to bottom without detours.

- Say what and why, never restate the code. `// count a miss` above `count <= count + 1` is deleted.
- One or two lines per comment. More belongs in a README. (Guide)
- Plain sentences. No `;`, `:` or `--` in comment prose. Use two short sentences instead of one joined one.
- Full stops. Trailing comments and one-sentence headings have none. A comment of two or more sentences ends each with one.
- A comment goes in one of three places.
  - One declaration, one state or one assignment gets a trailing comment on its line.
  - A group of related lines gets one heading comment above the group. The heading describes the whole group.
  - A comment too long to trail its line goes directly above it, never below.
- Trailing comments start two spaces after the code. In a group they are aligned in one column.
- Lists of named items carry their description on each item. FSM states and enum values each get a trailing comment, under one heading for the list.

  ```systemverilog
  // One state per cycle. The number counts cycles from the IDLE cycle that
  // accepts the update. A rejected update goes back to IDLE after DECODE.
  typedef enum logic [3:0] {
    IDLE,       // 0  accept an update and latch it
    LOAD,       // 1  copy the side's levels into side_copy and set book_busy
    ...
  ```

- Section headings are words. A heading says what the code does, or is a short label for a plain group (`// Outputs`). It may name a state to say where a value is set or used, as in `// DECODE logic. Decides what the update does.` No marker lines such as `// ----` or `// ====` inside a module or package.
- A blank line before every commented group, so each comment sits with the lines it describes. The first line inside a block needs none.
- No history. No "ROUND 4", "was X, now Y" or dates. Git keeps the history.
- No commented-out code.
- Only this file's facts. A rule that applies to every file lives here, not at the top of each module.
- Pointers lead somewhere useful. Do not point to a report that describes an older design.
- Comments do not repeat a parameter's value. Write "every level", not "all 16 levels".

## 4. Names

Whole words. A reader should not have to decode a name.

| Good                             | Bad                                           |
| -------------------------------- | --------------------------------------------- |
| `update_price_q`, `same_price_q` | `tgt_px`, `lvl_px_eq`                         |
| `side_copy`                      | `sel`, `slice` (a slice is also an FPGA cell) |
| `target_level_q`                 | `tgt_lvl`, `hit_central`                      |

Use one word for one idea throughout a file. If the level the update goes to is the "target", every signal about it is `target_*`. If a matching price is a "match", nothing else calls it a "hit".

A few short forms are used everywhere and count as whole words. `ct` (CommonTrader), `tob` (top of book, and "top" in comments), `qty`, `idx`, `rd`, `wr`, `ptr`, `en`, `addr`, `msg`, and `_W` for a width. So do protocol and interface names (`crc`, `fifo`, `mac`, `gmii`, `axis`, `tdata`) and a pipeline stage prefix such as `s0_`, explained once in the file header.

| Kind                                                                                                | Form                                                             |
| --------------------------------------------------------------------------------------------------- | ---------------------------------------------------------------- |
| signals, instances, functions                                                                       | `lower_snake_case`                                               |
| a register                                                                                          | `x_q`                                                            |
| the value a register loads at the next clock                                                        | `x_d`                                                            |
| other combinational signals                                                                         | no suffix                                                        |
| storage (arrays that keep data between updates, such as `book`, `tob`, `side_copy`), `state`, ports | no suffix                                                        |
| active low                                                                                          | `x_n`                                                            |
| synchroniser stages                                                                                 | `x_meta`, then `x_sync`                                          |
| clocks and resets                                                                                   | `*_clk`, `*_rst_n`                                               |
| AXI-Stream ports                                                                                    | `s_axis_*` in, `m_axis_*` out                                    |
| enum types and other types                                                                          | `x_e` and `x_t`                                                  |
| instances                                                                                           | `u_x`                                                            |
| parameters and constants                                                                            | `UPPER_CASE`                                                     |
| loop variables                                                                                      | words such as `level` and `asset`, never `l` (it looks like `1`) |

Some names are protected, because files outside the module use them. Rename a signal only if nothing outside its file uses the name, or update every user in the same change. The users are these.

- the constraint files in `vivado/constraints/`, which match register names such as `*_meta_reg`
- testbench hierarchical paths such as `dut.book` and `dut.u_order_book.x`
- the SVA bind files in `verif/tb/sva/`, which connect to RTL signals by name. Binds use `.*`, so a grep for the signal misses them. Read the checker's port list. Rename the checker's ports too, so both files use the same words.
- the software's copy of the alpha engine, `sw/ui/src/lib/defaultAlphaEngineSource.js` (regenerated from the RTL)

Port names never change.

## 5. Declarations

- One name per declaration, with a trailing comment unless the name or the group heading already says it. A `_d` and `_q` pair may share one line.
- An `x_d` is declared next to its `x_q`. When the `x_q` has a `max_fanout`, the `x_d` gets its own line just above the `x_q` lines instead, because the attribute must not apply to the `x_d`.
- Registers and their `_d` signals go in the declaration area. Other combinational signals are declared just above the `always_comb` that drives them.
- A value used only inside a loop is written inline, not stored in a module-level temporary, unless naming it keeps a line short (section 8).
- A value is computed in the state that registers it when that is one short line. Several related lines go in that step's `always_comb`, with `x_d` outputs.
- Storage that has no reset and can be read before it is written gets its initial value in the declaration, as in `= '{default: '0}`. Output ports are not storage.
- Enum values are left implicit unless the encoding matters outside the module.

## 6. Numbers

- Literals have explicit widths, as in `4'd4`, `'0` and `'1`. Loop bounds, array indices and comparisons with a loop variable may use a plain number.
- No bare numbers in logic except 0 and 1. Give a number a localparam, with the unit in the name when it has one (`HDR_LEN_BYTES`).
- Widths come from parameters (`MISS_COUNT_W`), not from a literal `[15:0]`.
- Two exceptions read better as numbers. An enum's own width (`typedef enum logic [3:0]`), and a small offset from a parameter (`side_copy[NUM_LEVELS-2]`).

## 7. Logic

- `always_ff` with non-blocking assignments for flops. `always_comb` with blocking assignments for logic. `assign` for one-liners.
- A sequential block only assigns reset values and next values. The logic goes in `always_comb`. A state machine is the exception. Each state may compute the values it registers, so the step stays next to its state, and the state machine stays one process however long it is.
- `unique case` for the state machine. Plain `case` everywhere else. Every `case` has a `default`. A `case` on an enum lists every value it uses by name, and the `default` only catches the rest.
- A long process that is not a state machine is split into named pieces.
- A value used in two places is computed once, in one named signal. A short comparison repeated inside one loop is fine, and reading an array is not a computation.
- Do not keep logic that can never matter. A redundant term makes a reader hunt for a special case that does not exist. If a guard is needed only for the language (such as an index that would be -1), say so in a trailing comment. Handling a reserved encoding is not redundant. Say what it catches.
- Pulses are cleared at the top of the clocked block every cycle, then set by the state that needs them.
- Loop variables are `int unsigned`.
- No Verilator warnings. `python verif/run_tb.py --lint` must pass, and CI runs it. Fix a warning with an explicit width or cast. When a warning can't be fixed, such as a comparison that is constant only for one parameter value, put `// verilator lint_off <RULE>` on the line above with the reason in a trailing comment, and `// verilator lint_on <RULE>` on the line after. A warning that a bench causes in `rtl/`, such as a `force` on a register, goes in `verif/verilator_waivers.vlt` instead, with the bench named, so the RTL stays clean.

## 8. Layout

- 2-space indent, no tabs.
- About 100 characters a line. (Guide)
- One statement per line. If a statement does not fit, name an intermediate signal instead of continuing it on the next line.

  ```systemverilog
  update_better[level] = is_bid ? update_higher_q[level] : update_lower_q[level];
  insert_here_d[level] = !level_used_q[level] || update_better[level];
  ```

- Every `if`, `else` and `for` has `begin` and `end`, even around one line. `begin` sits on the line of its `if`, `else`, `for` or `always`. `end else begin` is one line.
- A ternary whose condition is an expression puts it in brackets, as in `(level == target_level_q) ? a : b`. A single signal needs none. A chain of two reads left to right without extra brackets, as in `is_reduce ? QTY_FROM_DIFF : target_match_q ? QTY_FROM_SUM : QTY_FROM_UPDATE`. Use a `case` for more.
- Declarations, port lists and runs of assignments are aligned in columns, their trailing comments too. A run of short assignments carries its comments at the end of each line rather than above each one.

  ```systemverilog
  remove_d     = reduce_match && target_will_empty_q;               // REDUCE empties the level
  do_shift     = (is_add && !target_match_q) || remove_d;           // new price, or a removal
  do_write     = is_add || (reduce_match && !target_will_empty_q);  // ADD, or a partial REDUCE
  ```

- An attribute such as `(* max_fanout = N *)` goes in front of its own declaration. Lines without one keep the normal indent and are not padded to match. Attribute lines next to each other are aligned with each other, their trailing comments too.
- Blank lines separate the states of a state machine, and a block's declarations from its `always_comb`.
- Ports are connected by name.

## 9. Timing structures

The design meets its clock by a small margin. Readability work must not change how it is built.

- Keep every register stage, every `(* max_fanout = N *)` and every `ASYNC_REG`, with a short reason.
  - A heading may give the fanout reason for the lines of its group that carry one, using the word "fanout".
  - Otherwise each such line gets a short trailing comment. One trailing comment covers everything on its line, the register stage and the fanout alike.

  ```systemverilog
  (* max_fanout = 64 *)  book_state_e state;  // fanout, gates side_copy and every step register
  ```

  `max_fanout = N` makes Vivado replicate a register so each copy drives at most N loads. The values were tuned by hand.

- Keep `max_fanout` on registers only, never on a combinational `_d` signal.
- Keep resets as they are. Some modules reset asynchronously, some synchronously, and some storage has no runtime reset at all, each for a timing or clock reason. New code resets control flops (valid bits, state) synchronously in the core domain, on `core_rst_n` or on a registered copy such as `rst_q` when the fanout is large.
- A change to code, not only to comments, needs a Vivado build that still meets timing before it is committed.

## 10. Testbenches

- The last line of a bench stays exactly `<name> : N checks, M failures`. `verif/run_tb.py` reads it.
- Checks go through the shared functions of `verif/tb/common/ct_tb_pkg.sv` (`check`, `check_int`, `check_hex`, `check_min`). They print `[ ok ]` or `[FAIL]` and count into the package's `checks` and `errors`, which the summary line prints. A bench keeps no copy of them.
- Every wait on the design has a timeout.
- Random numbers come from `randomize()` or `$urandom`, never `$random`, so a seed reproduces a run.
- No side effects inside an `assert`.
- An SVA checker connects to what the RTL already computes (such as `is_miss`) instead of computing it again.
- Every change is run on Verilator. The xsim full suite runs once, before a push (`verif/README.md`).
- A new check comes with a mutant in `verif/mutants.txt` that it catches.

## 11. Where we differ from lowRISC

Following lowRISC here would rename interfaces other code depends on.

- Parameters and localparams stay `UPPER_CASE` (lowRISC uses `UpperCamelCase`). They appear in the constraint files, the testbenches and the software's copy of the alpha engine.
- Ports have no `_i` or `_o` suffix. The alpha engine's ports are the fixed interface every user strategy is written against.
- Resets stay as they are (section 9).
- Testbenches do not use UVM, so lowRISC's DV guide applies only where section 10 says so.

## 12. Checklist for a finished file

Use it on every file, whether a person or an agent wrote it. It lists what is most often missed. Sections 1 to 10 all apply.

### Layout and comments

- [ ] The module follows the order of section 1.
- [ ] The header follows section 2.
- [ ] Each heading describes its whole group.
- [ ] Comments on single lines and short runs trail the line.
- [ ] No `;`, `:` or `--` in comment prose, and full stops follow section 3.
- [ ] Every comment sits on or above the code it describes, never below.
- [ ] A blank line separates each commented group.
- [ ] No history, no commented-out code, no rule copied from this file, no pointer that leads nowhere.

### Names and declarations

- [ ] Whole-word names, one word per idea, loop variables included.
- [ ] Every register other than storage, `state` and ports ends in `_q`, and every `_d` has a matching `_q`.
- [ ] One name per declaration, combinational signals next to their block.
- [ ] Every renamed signal is updated in the constraint files, testbenches, SVA checkers and the software copy, or was not used there.

### Code

- [ ] One statement per line, every `if` with `begin` and `end`.
- [ ] Every `case` has a `default`.
- [ ] `python verif/run_tb.py --lint` shows no warnings, and every `lint_off` says why.
- [ ] No bare numbers outside section 6's exceptions, literals sized as section 6 says.
- [ ] No redundant logic, and a value used twice is computed once.
- [ ] Every `max_fanout`, `ASYNC_REG`, register stage and reset is still there, unchanged, and `max_fanout` sits on registers only.

### Proof that behaviour did not change

- [ ] `python verif/run_tb.py --sim verilator` passes.
- [ ] `python verif/run_tb.py` (xsim) passes for the benches that use the file.
- [ ] Check counts and `[SVA-COVER]` lines are identical to a run before the change.
- [ ] If any code changed, a Vivado build meets timing.
