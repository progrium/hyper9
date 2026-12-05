// h9wl's seat, clipboard, and Plan 9 input (design/wayland-compositor.md).
//
// The pointer and keyboard come from the window's Plan 9 files, /dev/mouse
// and /dev/kbd (/9/dev/... from Linux): mouse messages are "m X Y BUTTONS
// MSEC", and kbd's are kbdfs's, "k" or "K" and the runes of the keys held
// after a press or a release.
// Runes are mapped back to evdev keycodes for a US keymap, which xkbcommon
// compiles and every client gets. The clipboard is /dev/snarf.
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <linux/input-event-codes.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <unistd.h>
#include <xkbcommon/xkbcommon.h>

#include "h9wl.h"

// ---- seat ----

struct seatres {
	struct wl_resource *res;
	struct wl_list link;
};

static struct wl_list pointers, keyboards, devices;  // resources, per client

static void res_unlink(struct wl_resource *r) { wl_list_remove(wl_resource_get_link(r)); }

static void pointer_set_cursor(struct wl_client *c, struct wl_resource *r, uint32_t serial, struct wl_resource *sr, int32_t hx, int32_t hy) {
	if (!server.pointer_focus || wl_resource_get_client(server.pointer_focus->res) != c) return;
	server.cursor_hidden = sr == NULL;
	if (sr) {
		struct surface *s = wl_resource_get_user_data(sr);
		if (s->role == ROLE_NONE) s->role = ROLE_CURSOR;
		server.cursor = s;
	} else {
		server.cursor = NULL;
	}
	server.cursor_hx = hx;
	server.cursor_hy = hy;
	schedule_repaint();
}

static void res_release(struct wl_client *c, struct wl_resource *r) { wl_resource_destroy(r); }

static const struct wl_pointer_interface pointer_impl = {pointer_set_cursor, res_release};
static const struct wl_keyboard_interface keyboard_impl = {res_release};

static void send_keymap(struct wl_resource *k) {
	wl_keyboard_send_keymap(k, WL_KEYBOARD_KEYMAP_FORMAT_XKB_V1, server.keymap_fd, server.keymap_size);
	if (wl_resource_get_version(k) >= WL_KEYBOARD_REPEAT_INFO_SINCE_VERSION) wl_keyboard_send_repeat_info(k, 25, 500);
}

static void kbd_enter_one(struct wl_resource *k, struct surface *s) {
	struct wl_array keys;
	wl_array_init(&keys);
	wl_keyboard_send_enter(k, next_serial(), s->res, &keys);
	wl_array_release(&keys);
	wl_keyboard_send_modifiers(k, next_serial(), server.mods_depressed, server.mods_latched, server.mods_locked, server.group);
}

static void seat_get_pointer(struct wl_client *c, struct wl_resource *r, uint32_t id) {
	struct wl_resource *p = wl_resource_create(c, &wl_pointer_interface, wl_resource_get_version(r), id);
	if (!p) {
		wl_client_post_no_memory(c);
		return;
	}
	wl_resource_set_implementation(p, &pointer_impl, NULL, res_unlink);
	wl_list_insert(&pointers, wl_resource_get_link(p));
}

static void seat_get_keyboard(struct wl_client *c, struct wl_resource *r, uint32_t id) {
	struct wl_resource *k = wl_resource_create(c, &wl_keyboard_interface, wl_resource_get_version(r), id);
	if (!k) {
		wl_client_post_no_memory(c);
		return;
	}
	wl_resource_set_implementation(k, &keyboard_impl, NULL, res_unlink);
	wl_list_insert(&keyboards, wl_resource_get_link(k));
	send_keymap(k);
	if (server.kbd_focus && wl_resource_get_client(server.kbd_focus->res) == c) kbd_enter_one(k, server.kbd_focus);
}

static void seat_get_touch(struct wl_client *c, struct wl_resource *r, uint32_t id) {
	wl_resource_post_error(r, WL_SEAT_ERROR_MISSING_CAPABILITY, "no touch");
}

static const struct wl_seat_interface seat_impl = {seat_get_pointer, seat_get_keyboard, seat_get_touch, res_release};

static void bind_seat(struct wl_client *c, void *data, uint32_t version, uint32_t id) {
	struct wl_resource *r = wl_resource_create(c, &wl_seat_interface, version, id);
	if (!r) return;
	wl_resource_set_implementation(r, &seat_impl, NULL, NULL);
	wl_seat_send_capabilities(r, WL_SEAT_CAPABILITY_POINTER | WL_SEAT_CAPABILITY_KEYBOARD);
	if (version >= WL_SEAT_NAME_SINCE_VERSION) wl_seat_send_name(r, "seat0");
}

void seat_init(void) {
	wl_list_init(&pointers);
	wl_list_init(&keyboards);
	wl_list_init(&devices);
	struct xkb_context *ctx = xkb_context_new(XKB_CONTEXT_NO_FLAGS);
	struct xkb_rule_names names = {.rules = NULL, .model = "pc105", .layout = "us"};
	struct xkb_keymap *km = ctx ? xkb_keymap_new_from_names(ctx, &names, XKB_KEYMAP_COMPILE_NO_FLAGS) : NULL;
	if (!km) {
		fprintf(stderr, "h9wl: xkbcommon couldn't compile a US keymap (is xkeyboard-config installed?)\n");
		exit(1);
	}
	char *s = xkb_keymap_get_as_string(km, XKB_KEYMAP_FORMAT_TEXT_V1);
	server.keymap_size = strlen(s) + 1;
	server.keymap_fd = memfd_create("h9wl-keymap", MFD_CLOEXEC);
	if (server.keymap_fd < 0 || write(server.keymap_fd, s, server.keymap_size) != (ssize_t)server.keymap_size) {
		fprintf(stderr, "h9wl: writing the keymap: %s\n", strerror(errno));
		exit(1);
	}
	free(s);
	server.xkb_state = xkb_state_new(km);
	wl_global_create(server.display, &wl_seat_interface, 7, NULL, bind_seat);
}

void seat_kbd_focus(struct surface *s) {
	if (server.kbd_focus == s) return;
	struct wl_resource *k;
	if (server.kbd_focus) {
		struct wl_client *oc = wl_resource_get_client(server.kbd_focus->res);
		wl_resource_for_each(k, &keyboards) if (wl_resource_get_client(k) == oc) wl_keyboard_send_leave(k, next_serial(), server.kbd_focus->res);
	}
	server.kbd_focus = s;
	if (s) {
		struct wl_client *c = wl_resource_get_client(s->res);
		wl_resource_for_each(k, &keyboards) if (wl_resource_get_client(k) == c) kbd_enter_one(k, s);
		data_offer_selection(c);
	}
	schedule_repaint();
}

static void pointer_frame(struct wl_client *c) {
	struct wl_resource *p;
	wl_resource_for_each(p, &pointers) if (wl_resource_get_client(p) == c && wl_resource_get_version(p) >= WL_POINTER_FRAME_SINCE_VERSION) wl_pointer_send_frame(p);
}

void seat_pointer_focus(struct surface *s, double sx, double sy) {
	struct wl_resource *p;
	if (server.pointer_focus == s) return;
	if (server.pointer_focus) {
		struct wl_client *oc = wl_resource_get_client(server.pointer_focus->res);
		wl_resource_for_each(p, &pointers) if (wl_resource_get_client(p) == oc) wl_pointer_send_leave(p, next_serial(), server.pointer_focus->res);
		pointer_frame(oc);
		// Back to h9wl's own arrow until the next client sets one.
		server.cursor = NULL;
		server.cursor_hidden = false;
	}
	server.pointer_focus = s;
	if (s) {
		struct wl_client *c = wl_resource_get_client(s->res);
		wl_resource_for_each(p, &pointers) if (wl_resource_get_client(p) == c) wl_pointer_send_enter(p, next_serial(), s->res, wl_fixed_from_double(sx), wl_fixed_from_double(sy));
		pointer_frame(c);
	}
}

void seat_surface_gone(struct surface *s) {
	if (server.pointer_focus == s) server.pointer_focus = NULL;
	if (server.kbd_focus == s) server.kbd_focus = NULL;
}

// ---- input events ----

static double focus_sx, focus_sy;

void input_pointer_motion(double x, double y, uint32_t ms) {
	double ox = server.cx, oy = server.cy;
	if (x < 0) x = 0;
	if (y < 0) y = 0;
	if (x >= server.mode.w) x = server.mode.w - 1;
	if (y >= server.mode.h) y = server.mode.h - 1;
	server.cx = x;
	server.cy = y;
	schedule_repaint();
	if (server.moving) {
		server.moving->x = (int)x - server.move_dx;
		server.moving->y = (int)y - server.move_dy;
		return;
	}
	if (server.resizing) {
		resize_motion(x, y);
		return;
	}
	double sx = 0, sy = 0;
	struct surface *s = surface_at(x, y, &sx, &sy);
	if (s && sx < 0) s = NULL;  // a title bar
	if (server.buttons && server.pointer_focus) {
		// An implicit grab: motion goes to the surface the press went to.
		s = server.pointer_focus;
		sx = focus_sx + (x - ox);
		sy = focus_sy + (y - oy);
	}
	seat_pointer_focus(s, sx, sy);
	if (!s) return;
	focus_sx = sx;
	focus_sy = sy;
	struct wl_client *c = wl_resource_get_client(s->res);
	struct wl_resource *p;
	wl_resource_for_each(p, &pointers) if (wl_resource_get_client(p) == c) wl_pointer_send_motion(p, ms, wl_fixed_from_double(sx), wl_fixed_from_double(sy));
	pointer_frame(c);
}

static struct xdgsurf *toplevel_of(struct surface *s) {
	while (s && s->role == ROLE_SUB && s->sub) s = s->sub->parent;
	if (!s || !s->xdg) return NULL;
	struct xdgsurf *x = s->xdg;
	while (x && x->role == XDG_POPUP) x = x->parent;
	return x;
}

void input_pointer_button(uint32_t button, bool pressed, uint32_t ms) {
	uint32_t bit = button == BTN_LEFT ? 1 : button == BTN_MIDDLE ? 2 : 4;
	if (pressed) server.buttons |= bit;
	else server.buttons &= ~bit;
	if (!pressed && !server.buttons) {
		server.moving = NULL;
		if (server.resizing) {
			resize_end();
			return;
		}
	}
	if (pressed) {
		double sx, sy;
		struct surface *s = surface_at(server.cx, server.cy, &sx, &sy);
		struct xdgsurf *top = toplevel_of(s);
		if (top && server.kbd_focus != top->surface) focus_toplevel(top);
		if (s && sx < 0 && top) {
			// A press on a title bar moves the window.
			server.moving = top;
			server.move_dx = (int)server.cx - top->x;
			server.move_dy = (int)server.cy - top->y;
			return;
		}
	}
	struct surface *f = server.pointer_focus;
	if (!f) return;
	struct wl_client *c = wl_resource_get_client(f->res);
	struct wl_resource *p;
	uint32_t serial = next_serial();
	wl_resource_for_each(p, &pointers) if (wl_resource_get_client(p) == c) wl_pointer_send_button(p, serial, ms, button, pressed ? WL_POINTER_BUTTON_STATE_PRESSED : WL_POINTER_BUTTON_STATE_RELEASED);
	pointer_frame(c);
}

void input_pointer_axis(int dy, uint32_t ms) {
	struct surface *f = server.pointer_focus;
	if (!f) return;
	struct wl_client *c = wl_resource_get_client(f->res);
	struct wl_resource *p;
	wl_resource_for_each(p, &pointers) if (wl_resource_get_client(p) == c) {
		if (wl_resource_get_version(p) >= WL_POINTER_AXIS_SOURCE_SINCE_VERSION) wl_pointer_send_axis_source(p, WL_POINTER_AXIS_SOURCE_WHEEL);
		if (wl_resource_get_version(p) >= WL_POINTER_AXIS_DISCRETE_SINCE_VERSION && wl_resource_get_version(p) < 8) wl_pointer_send_axis_discrete(p, WL_POINTER_AXIS_VERTICAL_SCROLL, dy);
		if (wl_resource_get_version(p) >= 8) wl_pointer_send_axis_value120(p, WL_POINTER_AXIS_VERTICAL_SCROLL, dy * 120);
		wl_pointer_send_axis(p, ms, WL_POINTER_AXIS_VERTICAL_SCROLL, wl_fixed_from_int(dy * 15));
	}
	pointer_frame(c);
}

void input_key(uint32_t key, bool pressed, uint32_t ms) {
	xkb_state_update_key(server.xkb_state, key + 8, pressed ? XKB_KEY_DOWN : XKB_KEY_UP);
	uint32_t dep = xkb_state_serialize_mods(server.xkb_state, XKB_STATE_MODS_DEPRESSED);
	uint32_t lat = xkb_state_serialize_mods(server.xkb_state, XKB_STATE_MODS_LATCHED);
	uint32_t loc = xkb_state_serialize_mods(server.xkb_state, XKB_STATE_MODS_LOCKED);
	uint32_t grp = xkb_state_serialize_layout(server.xkb_state, XKB_STATE_LAYOUT_EFFECTIVE);
	bool modchange = dep != server.mods_depressed || lat != server.mods_latched || loc != server.mods_locked || grp != server.group;
	server.mods_depressed = dep, server.mods_latched = lat, server.mods_locked = loc, server.group = grp;
	struct surface *f = server.kbd_focus;
	if (!f) return;
	struct wl_client *c = wl_resource_get_client(f->res);
	struct wl_resource *k;
	wl_resource_for_each(k, &keyboards) if (wl_resource_get_client(k) == c) {
		wl_keyboard_send_key(k, next_serial(), ms, key, pressed ? WL_KEYBOARD_KEY_STATE_PRESSED : WL_KEYBOARD_KEY_STATE_RELEASED);
		if (modchange) wl_keyboard_send_modifiers(k, next_serial(), dep, lat, loc, grp);
	}
}

// ---- Plan 9 runes to evdev keys ----

struct keymap {
	uint32_t key;
	bool shift;
};

static struct keymap rune_key(uint32_t r) {
	static const char *rows[] = {"`1234567890-=", "qwertyuiop[]\\", "asdfghjkl;'", "zxcvbnm,./"};
	static const char *shifted[] = {"~!@#$%^&*()_+", "QWERTYUIOP{}|", "ASDFGHJKL:\"", "ZXCVBNM<>?"};
	static const uint32_t starts[] = {KEY_GRAVE, KEY_Q, KEY_A, KEY_Z};
	for (int row = 0; row < 4; row++) {
		for (int i = 0; rows[row][i]; i++) {
			uint32_t k = row == 0 ? (i == 0 ? KEY_GRAVE : KEY_1 + i - 1) : starts[row] + i;
			if (row == 1 && i >= 10) k = i == 10 ? KEY_LEFTBRACE : i == 11 ? KEY_RIGHTBRACE : KEY_BACKSLASH;
			if (row == 2 && i >= 9) k = i == 9 ? KEY_SEMICOLON : KEY_APOSTROPHE;
			if (row == 3 && i >= 7) k = i == 7 ? KEY_COMMA : i == 8 ? KEY_DOT : KEY_SLASH;
			if (row == 0 && i >= 11) k = i == 11 ? KEY_MINUS : KEY_EQUAL;
			if (r == (uint8_t)rows[row][i]) return (struct keymap){k, false};
			if (r == (uint8_t)shifted[row][i]) return (struct keymap){k, true};
		}
	}
	enum { KF = 0xF000, Spec = 0xF800 };
	if (r >= KF + 1 && r <= KF + 10) return (struct keymap){KEY_F1 + r - KF - 1, false};
	if (r == KF + 11) return (struct keymap){KEY_F11, false};
	if (r == KF + 12) return (struct keymap){KEY_F12, false};
	switch (r) {
	case ' ': return (struct keymap){KEY_SPACE, false};
	case '\n': case '\r': return (struct keymap){KEY_ENTER, false};
	case '\t': return (struct keymap){KEY_TAB, false};
	case 0x08: return (struct keymap){KEY_BACKSPACE, false};
	case 0x7f: return (struct keymap){KEY_DELETE, false};
	case 0x1b: return (struct keymap){KEY_ESC, false};
	case KF | 0x0D: return (struct keymap){KEY_HOME, false};
	case KF | 0x0E: return (struct keymap){KEY_UP, false};
	case Spec | 0x00: return (struct keymap){KEY_DOWN, false};
	case KF | 0x0F: return (struct keymap){KEY_PAGEUP, false};
	case KF | 0x10: return (struct keymap){KEY_SYSRQ, false};
	case KF | 0x11: return (struct keymap){KEY_LEFT, false};
	case KF | 0x12: return (struct keymap){KEY_RIGHT, false};
	case KF | 0x13: return (struct keymap){KEY_PAGEDOWN, false};
	case KF | 0x14: return (struct keymap){KEY_INSERT, false};
	case KF | 0x15: return (struct keymap){KEY_LEFTALT, false};
	case KF | 0x16: return (struct keymap){KEY_LEFTSHIFT, false};
	case KF | 0x17: return (struct keymap){KEY_LEFTCTRL, false};
	case KF | 0x18: return (struct keymap){KEY_END, false};
	case Spec | 0x64: return (struct keymap){KEY_CAPSLOCK, false};
	case Spec | 0x67: return (struct keymap){KEY_RIGHTALT, false};
	case Spec | 0x68: return (struct keymap){KEY_LEFTMETA, false};
	}
	// Control characters: ^A is 1, and so on.
	if (r >= 1 && r <= 26) return rune_key('a' + r - 1);
	return (struct keymap){0, false};
}

// keys_down tracks which evdev key each down rune pressed, and whether h9wl
// added a shift for it, so its up undoes the same.
static struct {
	uint32_t rune, key;
	bool shift;
} downs[32];

static void rune_event(uint32_t r, bool down, uint32_t ms) {
	if (down) {
		struct keymap k = rune_key(r);
		if (!k.key) return;
		bool shift_held = xkb_state_mod_name_is_active(server.xkb_state, XKB_MOD_NAME_SHIFT, XKB_STATE_MODS_DEPRESSED) > 0;
		bool add = k.shift && !shift_held;
		if (add) input_key(KEY_LEFTSHIFT, true, ms);
		input_key(k.key, true, ms);
		for (int i = 0; i < 32; i++)
			if (!downs[i].rune) {
				downs[i].rune = r, downs[i].key = k.key, downs[i].shift = add;
				break;
			}
		return;
	}
	for (int i = 0; i < 32; i++)
		if (downs[i].rune == r) {
			input_key(downs[i].key, false, ms);
			if (downs[i].shift) input_key(KEY_LEFTSHIFT, false, ms);
			downs[i].rune = 0;
			return;
		}
}

// held_now takes a kbd message's runes, the keys held now, and turns the
// difference from the keys held before into presses and releases.
static uint32_t held[32];
static int nheld;

static void held_now(const char *p, uint32_t ms) {
	uint32_t now[32];
	int n = 0;
	const uint8_t *u = (const uint8_t *)p;
	while (*u && n < 32) {
		uint32_t r;
		if (u[0] < 0x80) r = *u++;
		else if ((u[0] & 0xE0) == 0xC0 && u[1]) r = (u[0] & 0x1F) << 6 | (u[1] & 0x3F), u += 2;
		else if ((u[0] & 0xF0) == 0xE0 && u[1] && u[2]) r = (u[0] & 0x0F) << 12 | (u[1] & 0x3F) << 6 | (u[2] & 0x3F), u += 3;
		else if (u[1] && u[2] && u[3]) r = (u[0] & 0x07) << 18 | (u[1] & 0x3F) << 12 | (u[2] & 0x3F) << 6 | (u[3] & 0x3F), u += 4;
		else break;
		now[n++] = r;
	}
	for (int i = 0; i < nheld; i++) {
		bool still = false;
		for (int j = 0; j < n; j++) still |= now[j] == held[i];
		if (!still) rune_event(held[i], false, ms);
	}
	for (int j = 0; j < n; j++) {
		bool was = false;
		for (int i = 0; i < nheld; i++) was |= now[j] == held[i];
		if (!was) rune_event(now[j], true, ms);
	}
	memcpy(held, now, sizeof(uint32_t) * n);
	nheld = n;
}

// ---- readers: each Plan 9 file is read by a thread into a pipe ----

struct reader {
	int fd, pipe[2];
	char buf[4096];
	size_t len;
};

static struct reader mouse = {.fd = -1}, kbd = {.fd = -1};

static void *reader_main(void *arg) {
	struct reader *r = arg;
	char buf[1024];
	for (;;) {
		ssize_t n = read(r->fd, buf, sizeof buf);
		if (n < 0 && errno == EINTR) continue;
		if (n <= 0) break;
		if (write(r->pipe[1], buf, n) != n) break;
	}
	close(r->pipe[1]);
	return NULL;
}

static int start_reader(struct reader *r, const char *const *paths) {
	for (int i = 0; paths[i]; i++) {
		r->fd = open(paths[i], O_RDONLY | O_CLOEXEC);
		if (r->fd >= 0) break;
	}
	if (r->fd < 0) return -1;
	if (pipe2(r->pipe, O_CLOEXEC | O_NONBLOCK) < 0) return -1;
	pthread_t t;
	pthread_create(&t, NULL, reader_main, r);
	pthread_detach(t);
	return 0;
}

static int mouse_lastb;
static struct wl_event_source *mouse_ev, *kbd_ev;

// gone stops reading a file at its end.
static void gone(void *data) {
	struct wl_event_source **e = data;
	if (*e) wl_event_source_remove(*e);
	*e = NULL;
}

static int on_mouse(int fd, uint32_t mask, void *data) {
	ssize_t n = read(fd, mouse.buf + mouse.len, sizeof mouse.buf - mouse.len);
	if (n <= 0) {
		if (n == 0) gone(data);
		return 0;
	}
	mouse.len += n;
	// Each message is 49 bytes: "m", then four 11-digit fields and blanks.
	size_t off = 0;
	while (mouse.len - off >= 49) {
		char *m = mouse.buf + off;
		off += 49;
		int x, y, b;
		unsigned long ms;
		if (m[0] != 'm' || sscanf(m + 1, "%d %d %d %lu", &x, &y, &b, &ms) != 4) continue;
		input_pointer_motion(x, y, (uint32_t)ms);
		static const uint32_t btn[3] = {BTN_LEFT, BTN_MIDDLE, BTN_RIGHT};
		for (int i = 0; i < 3; i++)
			if ((b ^ mouse_lastb) & (1 << i)) input_pointer_button(btn[i], b & (1 << i), (uint32_t)ms);
		if ((b & 8) && !(mouse_lastb & 8)) input_pointer_axis(-1, (uint32_t)ms);
		if ((b & 16) && !(mouse_lastb & 16)) input_pointer_axis(1, (uint32_t)ms);
		mouse_lastb = b;
	}
	memmove(mouse.buf, mouse.buf + off, mouse.len - off);
	mouse.len -= off;
	return 0;
}

static int on_kbd(int fd, uint32_t mask, void *data) {
	ssize_t n = read(fd, kbd.buf + kbd.len, sizeof kbd.buf - kbd.len);
	if (n <= 0) {
		if (n == 0) gone(data);
		return 0;
	}
	kbd.len += n;
	size_t off = 0;
	for (;;) {
		char *m = kbd.buf + off;
		char *z = memchr(m, 0, kbd.buf + kbd.len - m);
		if (!z) break;
		off = z + 1 - kbd.buf;
		if (m[0] == 'k' || m[0] == 'K') held_now(m + 1, now_ms());
	}
	memmove(kbd.buf, kbd.buf + off, kbd.len - off);
	kbd.len -= off;
	return 0;
}

// ---- clipboard: wl_data_device and /dev/snarf ----

static const char *snarf_paths[] = {"/dev/snarf", "/9/dev/snarf", NULL};
static const char *text_types[] = {"text/plain;charset=utf-8", "text/plain", "UTF8_STRING", "TEXT", "STRING", NULL};

static bool is_text(const char *mime) {
	for (int i = 0; text_types[i]; i++)
		if (!strcmp(mime, text_types[i])) return true;
	return false;
}

struct source {
	struct wl_resource *res;
	struct wl_array mimes;  // char *
};

static void source_offer(struct wl_client *c, struct wl_resource *r, const char *mime) {
	struct source *s = wl_resource_get_user_data(r);
	char **p = wl_array_add(&s->mimes, sizeof *p);
	if (p) *p = strdup(mime);
}

static void source_destroy(struct wl_client *c, struct wl_resource *r) { wl_resource_destroy(r); }
static void source_set_actions(struct wl_client *c, struct wl_resource *r, uint32_t a) {}

static const struct wl_data_source_interface source_impl = {source_offer, source_destroy, source_set_actions};

static void source_gone(struct wl_resource *r) {
	struct source *s = wl_resource_get_user_data(r);
	char **p;
	wl_array_for_each(p, &s->mimes) free(*p);
	wl_array_release(&s->mimes);
	free(s);
	if (server.selection == r) server.selection = NULL;
}

// An offer names either a client's source or, when source is NULL, the
// text h9wl read from /dev/snarf.
static void offer_accept(struct wl_client *c, struct wl_resource *r, uint32_t serial, const char *mime) {}

static void offer_receive(struct wl_client *c, struct wl_resource *r, const char *mime, int32_t fd) {
	struct wl_resource *src = wl_resource_get_user_data(r);
	if (src && src == server.selection) {
		wl_data_source_send_send(src, mime, fd);
	} else if (!src && server.snarf) {
		// Small enough to write at once; a client reading slowly gets a
		// short write and the rest is dropped.
		int fl = fcntl(fd, F_GETFL);
		fcntl(fd, F_SETFL, fl | O_NONBLOCK);
		if (write(fd, server.snarf, server.snarf_len) < 0) (void)0;
	}
	close(fd);
}

static void offer_destroy(struct wl_client *c, struct wl_resource *r) { wl_resource_destroy(r); }
static void offer_finish(struct wl_client *c, struct wl_resource *r) {}
static void offer_set_actions(struct wl_client *c, struct wl_resource *r, uint32_t a, uint32_t p) {}

static const struct wl_data_offer_interface offer_impl = {offer_accept, offer_receive, offer_destroy, offer_finish, offer_set_actions};

static void device_start_drag(struct wl_client *c, struct wl_resource *r, struct wl_resource *src, struct wl_resource *origin, struct wl_resource *icon, uint32_t serial) {}

static void selection_gone(struct wl_listener *l, void *data) {
	server.selection = NULL;
	wl_list_remove(&server.selection_destroy.link);
	wl_list_init(&server.selection_destroy.link);
}

// The snarf pipe: when a client sets the selection, h9wl asks it for text
// through a pipe and writes what comes back to /dev/snarf.
static struct {
	int fd;
	char *buf;
	size_t len, cap;
	struct wl_event_source *ev;
} grab = {.fd = -1};

static void write_snarf(const char *p, size_t n) {
	for (int i = 0; snarf_paths[i]; i++) {
		int fd = open(snarf_paths[i], O_WRONLY | O_TRUNC | O_CLOEXEC);
		if (fd < 0) continue;
		if (write(fd, p, n) < 0) (void)0;
		close(fd);
		break;
	}
	free(server.snarf);
	server.snarf = malloc(n + 1);
	memcpy(server.snarf, p, n);
	server.snarf[n] = 0;
	server.snarf_len = n;
}

static int on_grab(int fd, uint32_t mask, void *data) {
	for (;;) {
		if (grab.len == grab.cap) {
			grab.cap = grab.cap ? grab.cap * 2 : 4096;
			if (grab.cap > (16u << 20)) break;
			grab.buf = realloc(grab.buf, grab.cap);
		}
		ssize_t n = read(fd, grab.buf + grab.len, grab.cap - grab.len);
		if (n > 0) {
			grab.len += n;
			continue;
		}
		if (n < 0 && errno == EAGAIN) return 0;
		break;
	}
	write_snarf(grab.buf, grab.len);
	wl_event_source_remove(grab.ev);
	grab.ev = NULL;
	close(grab.fd);
	grab.fd = -1;
	grab.len = 0;
	return 0;
}

static void fetch_selection(struct wl_resource *src) {
	struct source *s = wl_resource_get_user_data(src);
	const char *mime = NULL;
	char **p;
	wl_array_for_each(p, &s->mimes) if (is_text(*p)) {
		mime = *p;
		break;
	}
	if (!mime) return;
	int fds[2];
	if (pipe2(fds, O_CLOEXEC | O_NONBLOCK) < 0) return;
	if (grab.ev) {
		wl_event_source_remove(grab.ev);
		close(grab.fd);
	}
	grab.fd = fds[0];
	grab.len = 0;
	grab.ev = wl_event_loop_add_fd(server.loop, fds[0], WL_EVENT_READABLE, on_grab, NULL);
	wl_data_source_send_send(src, mime, fds[1]);
	close(fds[1]);
}

static void device_set_selection(struct wl_client *c, struct wl_resource *r, struct wl_resource *src, uint32_t serial) {
	if (server.selection && server.selection != src) {
		wl_data_source_send_cancelled(server.selection);
		wl_list_remove(&server.selection_destroy.link);
		wl_list_init(&server.selection_destroy.link);
	}
	server.selection = src;
	if (src) {
		server.selection_destroy.notify = selection_gone;
		wl_resource_add_destroy_listener(src, &server.selection_destroy);
		fetch_selection(src);
	}
	if (server.kbd_focus) data_offer_selection(wl_resource_get_client(server.kbd_focus->res));
}

static void device_release(struct wl_client *c, struct wl_resource *r) { wl_resource_destroy(r); }

static const struct wl_data_device_interface device_impl = {device_start_drag, device_set_selection, device_release};

static void read_snarf(void) {
	for (int i = 0; snarf_paths[i]; i++) {
		int fd = open(snarf_paths[i], O_RDONLY | O_CLOEXEC);
		if (fd < 0) continue;
		char *buf = NULL;
		size_t len = 0, cap = 0;
		for (;;) {
			if (len == cap) {
				cap = cap ? cap * 2 : 4096;
				buf = realloc(buf, cap + 1);
			}
			ssize_t n = read(fd, buf + len, cap - len);
			if (n <= 0) break;
			len += n;
		}
		close(fd);
		if (!buf) return;
		buf[len] = 0;
		if (!server.snarf || len != server.snarf_len || memcmp(buf, server.snarf, len)) {
			free(server.snarf);
			server.snarf = buf;
			server.snarf_len = len;
			// Text from Plan 9 replaces a client's selection.
			if (server.selection) {
				wl_data_source_send_cancelled(server.selection);
				wl_list_remove(&server.selection_destroy.link);
				wl_list_init(&server.selection_destroy.link);
				server.selection = NULL;
			}
		} else {
			free(buf);
		}
		return;
	}
}

void data_offer_selection(struct wl_client *c) {
	if (!server.selection) read_snarf();
	struct wl_resource *d;
	wl_resource_for_each(d, &devices) {
		if (wl_resource_get_client(d) != c) continue;
		if (!server.selection && !server.snarf) {
			wl_data_device_send_selection(d, NULL);
			continue;
		}
		struct wl_resource *o = wl_resource_create(c, &wl_data_offer_interface, wl_resource_get_version(d), 0);
		if (!o) continue;
		wl_resource_set_implementation(o, &offer_impl, server.selection, NULL);
		wl_data_device_send_data_offer(d, o);
		if (server.selection) {
			struct source *s = wl_resource_get_user_data(server.selection);
			char **p;
			wl_array_for_each(p, &s->mimes) wl_data_offer_send_offer(o, *p);
		} else {
			for (int i = 0; text_types[i]; i++) wl_data_offer_send_offer(o, text_types[i]);
		}
		wl_data_device_send_selection(d, o);
	}
}

static void mgr_create_source(struct wl_client *c, struct wl_resource *r, uint32_t id) {
	struct source *s = calloc(1, sizeof *s);
	s->res = wl_resource_create(c, &wl_data_source_interface, wl_resource_get_version(r), id);
	if (!s->res) {
		free(s);
		wl_client_post_no_memory(c);
		return;
	}
	wl_array_init(&s->mimes);
	wl_resource_set_implementation(s->res, &source_impl, s, source_gone);
}

static void mgr_get_device(struct wl_client *c, struct wl_resource *r, uint32_t id, struct wl_resource *seat) {
	struct wl_resource *d = wl_resource_create(c, &wl_data_device_interface, wl_resource_get_version(r), id);
	if (!d) {
		wl_client_post_no_memory(c);
		return;
	}
	wl_resource_set_implementation(d, &device_impl, NULL, res_unlink);
	wl_list_insert(&devices, wl_resource_get_link(d));
	if (server.kbd_focus && wl_resource_get_client(server.kbd_focus->res) == c) data_offer_selection(c);
}

static const struct wl_data_device_manager_interface mgr_impl = {mgr_create_source, mgr_get_device};

static void bind_mgr(struct wl_client *c, void *data, uint32_t version, uint32_t id) {
	struct wl_resource *r = wl_resource_create(c, &wl_data_device_manager_interface, version, id);
	if (r) wl_resource_set_implementation(r, &mgr_impl, NULL, NULL);
}

void data_init(void) {
	wl_list_init(&server.selection_destroy.link);
	wl_global_create(server.display, &wl_data_device_manager_interface, 3, NULL, bind_mgr);
}

void snarf_changed(const char *text, size_t n) { write_snarf(text, n); }

int input_init(void) {
	static const char *mice[] = {"/dev/mouse", "/9/dev/mouse", NULL};
	static const char *kbds[] = {"/dev/kbd", "/9/dev/kbd", NULL};
	if (getenv("H9WL_NO_INPUT")) return 0;
	if (start_reader(&mouse, mice) == 0) mouse_ev = wl_event_loop_add_fd(server.loop, mouse.pipe[0], WL_EVENT_READABLE, on_mouse, &mouse_ev);
	else fprintf(stderr, "h9wl: no /dev/mouse; the pointer is still\n");
	if (start_reader(&kbd, kbds) == 0) kbd_ev = wl_event_loop_add_fd(server.loop, kbd.pipe[0], WL_EVENT_READABLE, on_kbd, &kbd_ev);
	else fprintf(stderr, "h9wl: no /dev/kbd; no keys\n");
	return 0;
}
