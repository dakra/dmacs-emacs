/* gfxsprite.c --- characters drawn from their cell, for the gfx backends.
   Copyright (C) 2026 Free Software Foundation, Inc.

This file is part of GNU Emacs.

GNU Emacs is free software: you can redistribute it and/or modify
it under the terms of the GNU General Public License as published by
the Free Software Foundation, either version 3 of the License, or (at
your option) any later version.

GNU Emacs is distributed in the hope that it will be useful,
but WITHOUT ANY WARRANTY; without even the implied warranty of
MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
GNU General Public License for more details.

You should have received a copy of the GNU General Public License
along with GNU Emacs.  If not, see <https://www.gnu.org/licenses/>.


   Box-drawing, block, braille and powerline characters are meant to
   join across character cells.  A font cannot guarantee that: its
   glyphs have the height of the font, while a line can be taller (line
   spacing, a larger font on the same line), and a glyph can come from
   a fallback font with another design.  The functions here rasterize
   such a character for a given cell instead, as a coverage bitmap that
   a gfx driver caches and draws like a glyph (the driver's draw_sprite
   operation, see gfxdrv.h).  The wavy underline is rasterized here as
   well, one period at a time.  */

#include <config.h>

#if defined (HAVE_MTL) || defined (HAVE_GFX_GL)

#include <math.h>
#include <string.h>

#include "lisp.h"
#include "dispextern.h"
#include "gfxdrv.h"

/* A sprite under construction: W x H coverage bytes, rows from the
   top, and the thickness T of a light line.  */
struct sprite
{
  unsigned char *px;
  int w, h, t;
};

/* Set the pixels of [X0, X1) x [Y0, Y1) to coverage V.  */
static void
sprite_fill (struct sprite *sp, int x0, int y0, int x1, int y1, int v)
{
  x0 = max (x0, 0), y0 = max (y0, 0);
  x1 = min (x1, sp->w), y1 = min (y1, sp->h);
  if (x0 < x1)
    for (int y = y0; y < y1; y++)
      memset (sp->px + y * sp->w + x0, v, x1 - x0);
}

/* Coverage of a pixel whose center lies D pixels inside the edge of a
   shape, or outside of it for a negative D.  */
static double
sprite_edge (double d)
{
  return fmin (fmax (d + 0.5, 0), 1);
}

/* Raise the pixel at (X, Y) to COVERAGE, between 0 and 1.  */
static void
sprite_cover (struct sprite *sp, int x, int y, double coverage)
{
  unsigned char *p = sp->px + y * sp->w + x;
  int v = lround (255 * coverage);
  if (v > *p)
    *p = v;
}

/* Weights of the lines of a box-drawing character.  A line of weight N
   is N light lines thick, a double line with its gap.  */
enum { LIGHT = 1, HEAVY, DOUBLE };

/* Arms of the box-drawing characters U+2500 to U+257F that consist of
   straight lines between the middle and the edges of the cell: two
   bits each for the arm going up, right, down and left, from the low
   bits, holding its weight.  Zero for the others, the dashed lines,
   arcs and diagonals.  Generated from the Unicode character names.  */
static const unsigned char box_arms[128] =
{
  0x44, 0x88, 0x11, 0x22, 0x00, 0x00, 0x00, 0x00,
  0x00, 0x00, 0x00, 0x00, 0x14, 0x18, 0x24, 0x28,
  0x50, 0x90, 0x60, 0xA0, 0x05, 0x09, 0x06, 0x0A,
  0x41, 0x81, 0x42, 0x82, 0x15, 0x19, 0x16, 0x25,
  0x26, 0x1A, 0x29, 0x2A, 0x51, 0x91, 0x52, 0x61,
  0x62, 0x92, 0xA1, 0xA2, 0x54, 0x94, 0x58, 0x98,
  0x64, 0xA4, 0x68, 0xA8, 0x45, 0x85, 0x49, 0x89,
  0x46, 0x86, 0x4A, 0x8A, 0x55, 0x95, 0x59, 0x99,
  0x56, 0x65, 0x66, 0x96, 0x5A, 0xA5, 0x69, 0x9A,
  0xA9, 0xA6, 0x6A, 0xAA, 0x00, 0x00, 0x00, 0x00,
  0xCC, 0x33, 0x1C, 0x34, 0x3C, 0xD0, 0x70, 0xF0,
  0x0D, 0x07, 0x0F, 0xC1, 0x43, 0xC3, 0x1D, 0x37,
  0x3F, 0xD1, 0x73, 0xF3, 0xDC, 0x74, 0xFC, 0xCD,
  0x47, 0xCF, 0xDD, 0x77, 0xFF, 0x00, 0x00, 0x00,
  0x00, 0x00, 0x00, 0x00, 0x40, 0x01, 0x04, 0x10,
  0x80, 0x02, 0x08, 0x20, 0x48, 0x21, 0x84, 0x12,
};

/* Draw the straight lines ARMS, an element of box_arms.  */
static void
box_lines (struct sprite *sp, int arms)
{
  int w = sp->w, h = sp->h, t = sp->t;
  int up = arms & 3, right = arms >> 2 & 3, down = arms >> 4 & 3;
  int left = arms >> 6;

  /* The box in the middle of the cell where the arms meet: as wide as
     the thicker vertical arm and as high as the thicker horizontal
     one.  A light line through the middle of the cell is the middle
     lane of a double line there.  */
  int cx0 = (w - t * max (up, down)) / 2, cx1 = cx0 + t * max (up, down);
  int cy0 = (h - t * max (left, right)) / 2;
  int cy1 = cy0 + t * max (left, right);

  /* A double line is a band of three lanes without the middle one.
     Where double arms meet, the middle lanes of all of them are taken
     out of the union of the bands, which leaves the corners of the
     outer and the inner line.  The middle lane of an arm ends one lane
     before the far side of the box, unless the opposite arm continues
     it.  */
  if (up == DOUBLE)
    sprite_fill (sp, cx0, 0, cx1, cy1, 255);
  if (down == DOUBLE)
    sprite_fill (sp, cx0, cy0, cx1, h, 255);
  if (left == DOUBLE)
    sprite_fill (sp, 0, cy0, cx1, cy1, 255);
  if (right == DOUBLE)
    sprite_fill (sp, cx0, cy0, w, cy1, 255);
  if (up == DOUBLE)
    sprite_fill (sp, cx0 + t, 0, cx1 - t,
                 down == DOUBLE ? cy1 : cy1 - t, 0);
  if (down == DOUBLE)
    sprite_fill (sp, cx0 + t, up == DOUBLE ? cy0 : cy0 + t, cx1 - t, h, 0);
  if (left == DOUBLE)
    sprite_fill (sp, 0, cy0 + t, right == DOUBLE ? cx1 : cx1 - t,
                 cy1 - t, 0);
  if (right == DOUBLE)
    sprite_fill (sp, left == DOUBLE ? cx0 : cx0 + t, cy0 + t, w,
                 cy1 - t, 0);

  /* A light or heavy arm reaches from its edge to the far side of the
     box.  One that ends at a double line crossing the cell stops at
     the nearer of its two lines instead.  */
  if (up == LIGHT || up == HEAVY)
    sprite_fill (sp, (w - t * up) / 2, 0, (w - t * up) / 2 + t * up,
                 left == DOUBLE && right == DOUBLE && !down ? cy0 + t : cy1,
                 255);
  if (down == LIGHT || down == HEAVY)
    sprite_fill (sp, (w - t * down) / 2,
                 left == DOUBLE && right == DOUBLE && !up ? cy1 - t : cy0,
                 (w - t * down) / 2 + t * down, h, 255);
  if (left == LIGHT || left == HEAVY)
    sprite_fill (sp, 0, (h - t * left) / 2,
                 up == DOUBLE && down == DOUBLE && !right ? cx0 + t : cx1,
                 (h - t * left) / 2 + t * left, 255);
  if (right == LIGHT || right == HEAVY)
    sprite_fill (sp,
                 up == DOUBLE && down == DOUBLE && !left ? cx1 - t : cx0,
                 (h - t * right) / 2, w, (h - t * right) / 2 + t * right,
                 255);
}

/* Draw COUNT dashes of a line of WEIGHT across the cell, with half a
   gap at either end, so that the dashes continue evenly in the next
   cell.  */
static void
box_dashes (struct sprite *sp, int count, int weight, bool vertical)
{
  int length = vertical ? sp->h : sp->w;
  int thickness = sp->t * weight;
  int across = ((vertical ? sp->w : sp->h) - thickness) / 2;
  int gap = min (2 * sp->t, length / (2 * count));
  int ink = length - gap * count;
  int pos = gap / 2;

  for (int i = 0; i < count; i++)
    {
      int dash = ink / count + (i < ink % count);
      if (vertical)
        sprite_fill (sp, across, pos, across + thickness, pos + dash, 255);
      else
        sprite_fill (sp, pos, across, pos + dash, across + thickness, 255);
      pos += dash + gap;
    }
}

/* Draw a light quarter circle that joins a line to the middle of the
   left (SX is -1) or right (1) edge with one to the middle of the upper
   (SY is -1) or lower (1) edge.  Where the cell is longer than the
   circle, the line continues straight to the edge.  */
static void
box_arc (struct sprite *sp, int sx, int sy)
{
  int w = sp->w, h = sp->h, t = sp->t;
  double cx = (w - t) / 2 + t / 2.0, cy = (h - t) / 2 + t / 2.0;
  /* The largest radius that leaves the pixels along the two edges on
     the straight part of the line, where they match those of a
     straight line in the next cell.  */
  double r = fmin (sx > 0 ? w - cx : cx, sy > 0 ? h - cy : cy) - 0.5;
  /* Center of the circle.  */
  double ox = cx + sx * r, oy = cy + sy * r;

  for (int y = 0; y < h; y++)
    for (int x = 0; x < w; x++)
      {
        /* Position relative to the center of the circle, positive
           toward the two edges that the line reaches.  */
        double dx = (x + 0.5 - ox) * sx, dy = (y + 0.5 - oy) * sy;
        double d = INFINITY;
        if (dx <= 0 && dy <= 0)
          d = fabs (hypot (dx, dy) - r);
        if (dy >= 0)
          d = fmin (d, fabs (x + 0.5 - cx));
        if (dx >= 0)
          d = fmin (d, fabs (y + 0.5 - cy));
        sprite_cover (sp, x, y, sprite_edge (t / 2.0 - d));
      }
}

/* Draw light diagonals between opposite corners of the cell: RISING
   from the lower left to the upper right, FALLING from the upper left
   to the lower right.  */
static void
box_diagonals (struct sprite *sp, bool rising, bool falling)
{
  int w = sp->w, h = sp->h;
  double length = hypot (w, h);

  for (int y = 0; y < h; y++)
    for (int x = 0; x < w; x++)
      {
        double px = x + 0.5, py = y + 0.5, d = INFINITY;
        if (rising)
          d = fabs (h * px + w * py - (double) w * h) / length;
        if (falling)
          d = fmin (d, fabs (h * px - w * py) / length);
        sprite_cover (sp, x, y, sprite_edge (sp->t / 2.0 - d));
      }
}

/* N eighths of LENGTH, rounded to a whole pixel.  */
static int
eighths (int n, int length)
{
  return (n * length + 4) / 8;
}

/* Draw the block element C, U+2580 to U+259F.  */
static void
block_element (struct sprite *sp, int c)
{
  int w = sp->w, h = sp->h;
  /* The cell is split at the same pixel for both halves and for the
     quadrants.  */
  int xm = eighths (4, w), ym = h - eighths (4, h);

  if (c == 0x2580)              /* upper half */
    sprite_fill (sp, 0, 0, w, ym, 255);
  else if (c <= 0x2588)         /* lower one eighth to full block */
    sprite_fill (sp, 0, h - eighths (c - 0x2580, h), w, h, 255);
  else if (c <= 0x258F)         /* left seven eighths to one eighth */
    sprite_fill (sp, 0, 0, eighths (0x2590 - c, w), h, 255);
  else if (c == 0x2590)         /* right half */
    sprite_fill (sp, xm, 0, w, h, 255);
  else if (c <= 0x2593)         /* light, medium and dark shade */
    sprite_fill (sp, 0, 0, w, h, 64 * (c - 0x2590));
  else if (c == 0x2594)         /* upper one eighth */
    sprite_fill (sp, 0, 0, w, eighths (1, h), 255);
  else if (c == 0x2595)         /* right one eighth */
    sprite_fill (sp, w - eighths (1, w), 0, w, h, 255);
  else
    {
      /* Quadrants of U+2596 to U+259F: bits for the upper left, upper
         right, lower left and lower right one, from the low bit.  */
      static const unsigned char quadrants[] =
        { 4, 8, 1, 13, 9, 7, 11, 2, 6, 14 };
      int q = quadrants[c - 0x2596];
      if (q & 1)
        sprite_fill (sp, 0, 0, xm, ym, 255);
      if (q & 2)
        sprite_fill (sp, xm, 0, w, ym, 255);
      if (q & 4)
        sprite_fill (sp, 0, ym, xm, h, 255);
      if (q & 8)
        sprite_fill (sp, xm, ym, w, h, 255);
    }
}

/* Draw the braille pattern with DOTS, the low eight bits of its code:
   square dots, two columns of four, spaced half a cell and a quarter
   of a cell apart so that patterns continue evenly across cells.  */
static void
braille (struct sprite *sp, int dots)
{
  int w = sp->w, h = sp->h;
  int size = max (1, min (w / 4, h / 8));

  for (int i = 0; i < 8; i++)
    if (dots & 1 << i)
      {
        /* Dots 1 to 3 are the upper three of the left column, 4 to 6
           those of the right one, 7 and 8 the bottom row.  */
        int col = i < 6 ? i / 3 : i - 6;
        int row = i < 6 ? i % 3 : 3;
        int x = (w * (2 * col + 1) - 2 * size + 2) / 4;
        int y = (h * (2 * row + 1) - 4 * size + 4) / 8;
        sprite_fill (sp, x, y, x + size, y + size, 255);
      }
}

/* Draw a powerline separator: a triangle as high as the cell that
   points right, or left if MIRROR; filled, or only its two slanted
   sides if OUTLINE.  */
static void
powerline (struct sprite *sp, bool mirror, bool outline)
{
  int w = sp->w, h = sp->h;
  double length = hypot (w, h / 2.0);

  for (int y = 0; y < h; y++)
    for (int x = 0; x < w; x++)
      {
        double px = mirror ? w - (x + 0.5) : x + 0.5, py = y + 0.5;
        /* Distance inside the nearer slanted side.  */
        double d = fmin (w * py - h / 2.0 * px,
                         w * (h - py) - h / 2.0 * px) / length;
        double coverage = sprite_edge (d);
        if (outline)
          coverage -= sprite_edge (d - sp->t);
        sprite_cover (sp, x, y, coverage);
      }
}

/* Whether the point (X, Y) lies on a line one unit thick that runs
   for two units to the right and two units down from the origin and
   ends squarely.  */
static bool
underwave_stroke (double x, double y)
{
  return x + y >= 0 && x + y <= 4 && fabs (x - y) <= M_SQRT1_2;
}

/* Draw one period of a wavy underline with the shape that
   ns_draw_underwave strokes: a zigzag between the corners (0.5, 0.5),
   (2.5, 2.5) and (4.5, 0.5), in units of a quarter of the sprite's
   width.  The coverage of a pixel is the part of it that the zigzag
   covers, sampled on a grid.  */
static void
underwave (struct sprite *sp)
{
  enum { GRID = 16 };
  double unit = sp->w / 4.0;

  for (int y = 0; y < sp->h; y++)
    for (int x = 0; x < sp->w; x++)
      {
        int inside = 0;
        for (int i = 0; i < GRID * GRID; i++)
          {
            double px = (x + (i % GRID + 0.5) / GRID) / unit;
            double py = (y + (i / GRID + 0.5) / GRID) / unit;
            /* The falling stroke of this period, and the rising ones
               that end and begin in it.  */
            inside += (underwave_stroke (px - 0.5, py - 0.5)
                       || underwave_stroke (px + 1.5, 2.5 - py)
                       || underwave_stroke (px - 2.5, 2.5 - py));
          }
        sprite_cover (sp, x, y, (double) inside / (GRID * GRID));
      }
}

/* Return true if character C is drawn as a sprite.  */
bool
gfx_sprite_p (int c)
{
  return ((c >= 0x2500 && c <= 0x259F)          /* box drawing, blocks */
          || (c >= 0x2800 && c <= 0x28FF)       /* braille patterns */
          || (c >= 0xE0B0 && c <= 0xE0B3));     /* powerline separators */
}

/* Rasterize the sprite C, a character for which gfx_sprite_p holds or
   GFX_SPRITE_UNDERWAVE, for a cell of W x H pixels into PX: W * H
   coverage bytes, rows from the top.  */
void
gfx_sprite_render (int c, int w, int h, unsigned char *px)
{
  struct sprite sp = { px, w, h, max (1, eighths (1, w)) };
  memset (px, 0, (size_t) w * h);

  if (c == GFX_SPRITE_UNDERWAVE)
    underwave (&sp);
  else if (c >= 0xE0B0)
    powerline (&sp, c >= 0xE0B2, c & 1);
  else if (c >= 0x2800)
    braille (&sp, c - 0x2800);
  else if (c >= 0x2580)
    block_element (&sp, c);
  else if (box_arms[c - 0x2500])
    box_lines (&sp, box_arms[c - 0x2500]);
  else if (c >= 0x2571)         /* diagonals; U+2573 is their cross */
    box_diagonals (&sp, c != 0x2572, c != 0x2571);
  else if (c >= 0x256D)         /* arcs */
    box_arc (&sp, c == 0x256D || c == 0x2570 ? 1 : -1,
             c <= 0x256E ? 1 : -1);
  else if (c >= 0x254C)         /* two dashes */
    box_dashes (&sp, 2, c & 1 ? HEAVY : LIGHT, c & 2);
  else                          /* U+2504 to U+250B: three and four dashes */
    box_dashes (&sp, c < 0x2508 ? 3 : 4, c & 1 ? HEAVY : LIGHT, c & 2);
}

#endif /* HAVE_MTL || HAVE_GFX_GL */
