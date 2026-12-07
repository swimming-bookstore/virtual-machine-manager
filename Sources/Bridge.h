#ifndef VMM_BRIDGE_H
#define VMM_BRIDGE_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <sys/types.h>

typedef struct {
    uint8_t len;
    uint8_t present;
    uint8_t data[62];
} vmm_str64_t;

typedef struct {
    uint64_t stream_id;
    uint16_t len;
    uint8_t finish;
    uint8_t _pad[5];
    uint8_t data[4080];
} vmm_in_chunk_t;

typedef struct {
    uint64_t stream_id;
    int32_t code;
    uint16_t len;
    uint8_t present;
    uint8_t more;
    uint8_t data[4080];
} vmm_out_chunk_t;

typedef struct {
    uint32_t cols;
    uint32_t rows;
    uint32_t scrollback_len;
    uint32_t cursor_row;
    uint32_t cursor_col;
    uint32_t flags;
    uint64_t revision;
} vmm_vt_state_t;

typedef struct {
    uint32_t codepoint;
    uint32_t resolved_fg;
    uint32_t resolved_bg;
    uint8_t fg_tag;
    uint8_t fg_r;
    uint8_t fg_g;
    uint8_t fg_b;
    uint8_t bg_tag;
    uint8_t bg_r;
    uint8_t bg_g;
    uint8_t bg_b;
    uint8_t style;
    uint8_t continuation;
    uint8_t has_extra;
    uint8_t _pad;
} vmm_vt_cell_t;

typedef struct {
    uint16_t len;
    uint16_t total_cols;
    uint32_t _pad;
    vmm_vt_cell_t cells[64];
} vmm_vt_line_chunk_t;

uint64_t vmm_in_push(vmm_in_chunk_t chunk);
vmm_out_chunk_t vmm_out_pull(uint64_t stream_id);
vmm_out_chunk_t vmm_call(vmm_in_chunk_t req_chunk);

uint64_t vmm_vt_new(uint32_t cols, uint32_t rows);
void vmm_vt_free(uint64_t vt_id);
vmm_out_chunk_t vmm_vt_feed(uint64_t vt_id, vmm_in_chunk_t text_chunk);
void vmm_vt_resize(uint64_t vt_id, uint32_t cols, uint32_t rows);
void vmm_vt_reset(uint64_t vt_id);
void vmm_vt_prepare_new_session(uint64_t vt_id);
void vmm_vt_clear(uint64_t vt_id);
vmm_vt_state_t vmm_vt_state(uint64_t vt_id);
vmm_out_chunk_t vmm_vt_window_title(uint64_t vt_id);
vmm_out_chunk_t vmm_vt_shell_name(uint64_t vt_id);
vmm_out_chunk_t vmm_vt_plain_text(uint64_t vt_id);
vmm_out_chunk_t vmm_vt_text_range(uint64_t vt_id, ssize_t l0, ssize_t c0, ssize_t l1, ssize_t c1);
vmm_vt_line_chunk_t vmm_vt_line_chunk(uint64_t vt_id, ssize_t abs_line, size_t start_col);
vmm_str64_t vmm_vt_cell_grapheme(uint64_t vt_id, ssize_t abs_line, size_t col);
vmm_str64_t vmm_vt_encode_key(uint64_t vt_id, uint16_t key_code, uint32_t mods, vmm_str64_t chars, vmm_str64_t bare_chars);
vmm_out_chunk_t vmm_vt_format_paste(uint64_t vt_id, vmm_in_chunk_t text_chunk);

vmm_out_chunk_t vmm_initial_steps_json(void);
vmm_out_chunk_t vmm_visible_steps_json(vmm_in_chunk_t steps_chunk, bool cancelled);
vmm_str64_t vmm_step_face(vmm_str64_t id);
vmm_str64_t vmm_step_status(vmm_str64_t id, vmm_str64_t state);
vmm_str64_t vmm_format_bytes(double bytes);
double vmm_storage_min_center_x(double width, int64_t minimum, int64_t maximum, double min_width, double max_width, double knob_inset, double min_gap);
double vmm_clamped_panel_width(double width, double container_width, double min_width, double max_width, double min_main_width);

#endif
