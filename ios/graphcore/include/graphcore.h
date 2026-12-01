// z3's agent graph (ios/graphcore, Rust): simulation and sokol_gfx/Metal
// renderer. Main thread only. Positions are in points, y down.
#pragma once
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

typedef struct GcGraph GcGraph;

enum {
    GC_UNREAD = 1,
    GC_NEEDS_INPUT = 2,
    GC_WORKING = 4,
    GC_ENDED = 8,
    GC_HIGHLIGHT = 16,
};

enum { GC_ANIM_MOTION = 1, GC_ANIM_AMBIENT = 2, GC_ANIM_FLAME = 4 };

typedef struct { uint64_t id; uint32_t cluster; uint32_t flags; float color[4]; float radius; float width, height; } GcNode;
typedef struct { uint32_t id; float color[4]; } GcCluster;
typedef struct { float cx, cy, zoom; } GcCamera;
typedef struct { uint64_t id; float x, y, radius; uint32_t count; float half_w, half_h; } GcScreenPoint;

enum { GC_STYLE_ORBS = 0, GC_STYLE_CARDS = 1 };

GcGraph *gc_create(const void *mtl_device);
void gc_destroy(GcGraph *g);
void gc_set_background(GcGraph *g, float r, float green, float b);
void gc_set_nodes(GcGraph *g, const GcCluster *clusters, size_t cluster_count, const GcNode *nodes, size_t node_count);
void gc_resize(GcGraph *g, float width, float height, float scale);
GcCamera gc_get_camera(const GcGraph *g);
void gc_set_camera(GcGraph *g, GcCamera camera);
void gc_pan(GcGraph *g, float dx, float dy);
void gc_zoom_at(GcGraph *g, float factor, float x, float y);
void gc_fit(GcGraph *g, int64_t cluster, bool animate);
void gc_focus(GcGraph *g, uint64_t id, bool animate);
void gc_set_style(GcGraph *g, uint32_t style);
void gc_set_fire_palette(GcGraph *g, bool fire);
float gc_pill_amount(const GcGraph *g);
/* Hook for a mailbox message: a comet along the edge between two agents. */
void gc_comet(GcGraph *g, uint64_t from, uint64_t to);
uint32_t gc_frame(GcGraph *g, double now, const void *drawable, int32_t width, int32_t height);
uint32_t gc_animating(const GcGraph *g);
bool gc_hit(const GcGraph *g, float x, float y, float slop, uint64_t *id);
bool gc_drag_begin(GcGraph *g, uint64_t id);
void gc_drag_move(GcGraph *g, float x, float y);
void gc_drag_end(GcGraph *g);
size_t gc_node_points(const GcGraph *g, GcScreenPoint *out, size_t cap);
size_t gc_cluster_points(const GcGraph *g, GcScreenPoint *out, size_t cap);
