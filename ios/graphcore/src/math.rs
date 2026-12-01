//! Basic linear algebra types for graphics rendering.
//!
//! Some types use explicit alignment to match Metal's type requirements.

use std::fmt;

// ============================================================================
// Helper functions
// ============================================================================

#[inline]
pub fn float2(x: f32, y: f32) -> Float2 {
    Float2 { x, y }
}

#[inline]
pub fn float3(x: f32, y: f32, z: f32) -> Float3 {
    Float3 { x, y, z }
}

#[inline]
pub fn float4(x: f32, y: f32, z: f32, w: f32) -> Float4 {
    Float4 { x, y, z, w }
}

pub fn hex3(hex: &str) -> Float3 {
    Float3::hex(hex)
}

pub fn hex4(hex: &str) -> Float4 {
    Float4::hex(hex)
}

// ============================================================================
// Vertex
// ============================================================================

#[repr(C)]
#[derive(Clone, Copy)]
pub struct Vertex {
    pub pos: Float2,
    pub tex_coords: Float2,
    pub color: Float4,
}

impl Default for Vertex {
    fn default() -> Self {
        Self {
            pos: Float2 { x: 0.0, y: 0.0 },
            tex_coords: Float2 { x: 0.0, y: 0.0 },
            color: Float4 { x: 0.0, y: 0.0, z: 0.0, w: 0.0 },
        }
    }
}

impl Vertex {
    pub fn is_default(&self) -> bool {
        self.pos.x == 0.0 && self.pos.y == 0.0
            && self.tex_coords.x == 0.0 && self.tex_coords.y == 0.0
            && self.color.x == 0.0 && self.color.y == 0.0
            && self.color.z == 0.0 && self.color.w == 0.0
    }

    pub fn square(
        coords: SquareCoords,
        tex_coords: SquareCoords,
        color: Float4,
    ) -> [Vertex; 6] {
        let t = coords.t;
        let b = coords.b;
        let l = coords.l;
        let r = coords.r;

        let tl = float2(l, t);
        let tr = float2(r, t);
        let bl = float2(l, b);
        let br = float2(r, b);

        let txt = tex_coords.t;
        let txb = tex_coords.b;
        let txl = tex_coords.l;
        let txr = tex_coords.r;
        let tx_tl = float2(txl, txt);
        let tx_tr = float2(txr, txt);
        let tx_bl = float2(txl, txb);
        let tx_br = float2(txr, txb);

        [
            // triangle 1
            Vertex { pos: tl, tex_coords: tx_tl, color },
            Vertex { pos: tr, tex_coords: tx_tr, color },
            Vertex { pos: bl, tex_coords: tx_bl, color },
            // triangle 2
            Vertex { pos: tr, tex_coords: tx_tr, color },
            Vertex { pos: br, tex_coords: tx_br, color },
            Vertex { pos: bl, tex_coords: tx_bl, color },
        ]
    }
}

#[derive(Clone, Copy)]
pub struct SquareCoords {
    pub t: f32,
    pub b: f32,
    pub l: f32,
    pub r: f32,
}

// ============================================================================
// Scalar
// ============================================================================

#[repr(C)]
#[derive(Clone, Copy)]
pub struct Scalar {
    pub val: f32,
}

impl Default for Scalar {
    fn default() -> Self {
        Self { val: 0.0 }
    }
}

impl Scalar {
    pub fn new(v: f32) -> Self {
        Self { val: v }
    }

    pub fn ease<F: Fn(f32) -> f32>(start: Scalar, end: Scalar, t: f32, ease_fn: F) -> Scalar {
        Self::interpolate(start, end, ease_fn(t))
    }

    pub fn interpolate(start: Scalar, end: Scalar, t: f32) -> Scalar {
        Scalar { val: start.val + (end.val - start.val) * t }
    }

    #[inline]
    pub fn lerp(start: Scalar, end: Scalar, t: f32) -> Scalar {
        Self::interpolate(start, end, t)
    }

    pub fn mul_f(self, f: f32) -> Scalar {
        Scalar { val: self.val * f }
    }

    pub fn add(self, other: Scalar) -> Scalar {
        Scalar { val: self.val + other.val }
    }

    pub fn hermite(t: f32, p1: Scalar, s1: Scalar, p2: Scalar, s2: Scalar) -> Scalar {
        hermite_generic(t, p1, s1, p2, s2)
    }
}

// ============================================================================
// Float2
// ============================================================================

/// 2D vector, aligned to 8 bytes for Metal compatibility.
#[repr(C, align(8))]
#[derive(Clone, Copy)]
pub struct Float2 {
    pub x: f32,
    pub y: f32,
}

impl Default for Float2 {
    fn default() -> Self {
        float2(0.0, 0.0)
    }
}

impl PartialEq for Float2 {
    fn eq(&self, other: &Self) -> bool {
        self.x == other.x && self.y == other.y
    }
}

impl fmt::Display for Float2 {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "Float2[x = {}, y = {}]", self.x, self.y)
    }
}

impl fmt::Debug for Float2 {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "Float2[x = {}, y = {}]", self.x, self.y)
    }
}

impl Float2 {
    #[inline]
    pub fn new(x: f32, y: f32) -> Self {
        Float2 { x, y }
    }

    pub fn screen_to_ndc_vec(self, screen_size: Float2) -> Float2 {
        float2(2.0 * self.x / screen_size.x, 2.0 * self.y / screen_size.y)
    }

    pub fn screen_to_ndc_point(self, screen_size: Float2) -> Float2 {
        float2(
            (2.0 * self.x / screen_size.x) - 1.0,
            (2.0 * self.y / screen_size.y) - 1.0,
        )
    }

    pub fn screen_to_uv(self, screen_size: Float2) -> Float2 {
        float2(self.x / screen_size.x, self.y / screen_size.y)
    }

    pub fn div(self, other: Float2) -> Float2 {
        float2(self.x / other.x, self.y / other.y)
    }

    pub fn as_slice(&self) -> &[f32; 2] {
        unsafe { &*(self as *const Float2 as *const [f32; 2]) }
    }

    pub fn as_slice_mut(&mut self) -> &mut [f32; 2] {
        unsafe { &mut *(self as *mut Float2 as *mut [f32; 2]) }
    }

    pub fn add(self, other: Float2) -> Float2 {
        float2(self.x + other.x, self.y + other.y)
    }

    pub fn sub(self, other: Float2) -> Float2 {
        float2(self.x - other.x, self.y - other.y)
    }

    pub fn mul_f(self, scalar: f32) -> Float2 {
        float2(self.x * scalar, self.y * scalar)
    }

    pub fn interpolate(start: Float2, end: Float2, t: f32) -> Float2 {
        float2(
            start.x + (end.x - start.x) * t,
            start.y + (end.y - start.y) * t,
        )
    }

    pub fn hermite(t: f32, p1: Float2, s1: Float2, p2: Float2, s2: Float2) -> Float2 {
        hermite_generic(t, p1, s1, p2, s2)
    }

    pub fn magnitude(self) -> f32 {
        (self.x * self.x + self.y * self.y).sqrt()
    }

    pub fn norm(self) -> Float2 {
        let mag = self.magnitude();
        if mag > 0.0 {
            float2(self.x / mag, self.y / mag)
        } else {
            self
        }
    }

    pub fn ease<F: Fn(f32) -> f32>(start: Float2, end: Float2, t: f32, ease_fn: F) -> Float2 {
        float2(
            Scalar::ease(Scalar { val: start.x }, Scalar { val: end.x }, t, &ease_fn).val,
            Scalar::ease(Scalar { val: start.y }, Scalar { val: end.y }, t, &ease_fn).val,
        )
    }
}

// ============================================================================
// Float3
// ============================================================================

#[repr(C)]
#[derive(Clone, Copy)]
pub struct Float3 {
    pub x: f32,
    pub y: f32,
    pub z: f32,
}

impl Float3 {
    pub const WHITE: Float3 = Float3 { x: 1.0, y: 1.0, z: 1.0 };
    pub const BLUE: Float3 = Float3 { x: 0.0, y: 0.0, z: 1.0 };
    pub const YELLOW: Float3 = Float3 { x: 1.0, y: 1.0, z: 0.0 };
    pub const ORANGE: Float3 = Float3 { x: 1.0, y: 0.5, z: 0.0 };
    pub const RED: Float3 = Float3 { x: 1.0, y: 0.1, z: 0.0 };
}

impl Default for Float3 {
    fn default() -> Self {
        float3(0.0, 0.0, 0.0)
    }
}

impl Float3 {
    pub fn screen_to_ndc_vec(self, screen_size: Float2) -> Float3 {
        float3(
            2.0 * self.x / screen_size.x,
            2.0 * self.y / screen_size.y,
            self.z,
        )
    }

    pub fn screen_to_ndc_point(self, screen_size: Float2) -> Float3 {
        float3(
            (2.0 * self.x / screen_size.x) - 1.0,
            (2.0 * self.y / screen_size.y) - 1.0,
            self.z,
        )
    }

    pub fn interpolate(start: Float3, end: Float3, t: f32) -> Float3 {
        float3(
            start.x + (end.x - start.x) * t,
            start.y + (end.y - start.y) * t,
            start.z + (end.z - start.z) * t,
        )
    }

    pub fn mul_f(self, scalar: f32) -> Float3 {
        float3(self.x * scalar, self.y * scalar, self.z * scalar)
    }

    pub fn add(self, other: Float3) -> Float3 {
        Float3 {
            x: self.x + other.x,
            y: self.y + other.y,
            z: self.z + other.z,
        }
    }

    pub fn hermite(t: f32, p1: Float3, s1: Float3, p2: Float3, s2: Float3) -> Float3 {
        hermite_generic(t, p1, s1, p2, s2)
    }

    pub fn magnitude(self) -> f32 {
        (self.x * self.x + self.y * self.y + self.z * self.z).sqrt()
    }

    pub fn norm(self) -> Float3 {
        let mag = self.magnitude();
        if mag > 0.0 {
            float3(self.x / mag, self.y / mag, self.z / mag)
        } else {
            self
        }
    }

    pub fn cross(a: Float3, b: Float3) -> Float3 {
        float3(
            a.y * b.z - a.z * b.y,
            a.z * b.x - a.x * b.z,
            a.x * b.y - a.y * b.x,
        )
    }

    pub fn hex(s: &str) -> Float3 {
        let hex_str = if s.starts_with('#') { &s[1..] } else { s };
        float3(
            (hex_to_decimal(hex_str.as_bytes()[0]) * 16.0 + hex_to_decimal(hex_str.as_bytes()[1])) / 255.0,
            (hex_to_decimal(hex_str.as_bytes()[2]) * 16.0 + hex_to_decimal(hex_str.as_bytes()[3])) / 255.0,
            (hex_to_decimal(hex_str.as_bytes()[4]) * 16.0 + hex_to_decimal(hex_str.as_bytes()[5])) / 255.0,
        )
    }
}

// ============================================================================
// Float4
// ============================================================================

#[repr(C)]
#[derive(Clone, Copy)]
pub struct Float4 {
    pub x: f32,
    pub y: f32,
    pub z: f32,
    pub w: f32,
}

impl Float4 {
    pub const WHITE: Float4 = Float4 { x: 1.0, y: 1.0, z: 1.0, w: 1.0 };
    pub const BLUE: Float4 = Float4 { x: 0.0, y: 0.0, z: 1.0, w: 1.0 };
    pub const YELLOW: Float4 = Float4 { x: 1.0, y: 1.0, z: 0.0, w: 1.0 };
    pub const ORANGE: Float4 = Float4 { x: 1.0, y: 0.5, z: 0.0, w: 1.0 };
    pub const RED: Float4 = Float4 { x: 1.0, y: 0.1, z: 0.0, w: 1.0 };
}

impl Default for Float4 {
    fn default() -> Self {
        float4(0.0, 0.0, 0.0, 0.0)
    }
}

impl PartialEq for Float4 {
    fn eq(&self, other: &Self) -> bool {
        self.x == other.x && self.y == other.y && self.z == other.z && self.w == other.w
    }
}

impl Float4 {
    #[inline]
    pub fn new(x: f32, y: f32, z: f32, w: f32) -> Self {
        Float4 { x, y, z, w }
    }

    pub fn hex(s: &str) -> Float4 {
        let hex_str = if s.starts_with('#') { &s[1..] } else { s };
        // if (hex_str.len < 6) {
        //     @compileError("Invalid hex color string");
        // }
        Float4::new(
            (hex_to_decimal(hex_str.as_bytes()[0]) * 16.0 + hex_to_decimal(hex_str.as_bytes()[1])) / 255.0,
            (hex_to_decimal(hex_str.as_bytes()[2]) * 16.0 + hex_to_decimal(hex_str.as_bytes()[3])) / 255.0,
            (hex_to_decimal(hex_str.as_bytes()[4]) * 16.0 + hex_to_decimal(hex_str.as_bytes()[5])) / 255.0,
            1.0,
        )
    }

    pub fn add(self, other: Float4) -> Float4 {
        float4(self.x + other.x, self.y + other.y, self.z + other.z, self.w + other.w)
    }

    pub fn mul_f(self, scalar: f32) -> Float4 {
        float4(self.x * scalar, self.y * scalar, self.z * scalar, self.w * scalar)
    }

    pub fn to_float3(self) -> Float3 {
        float3(self.x, self.y, self.z)
    }

    pub fn to_hex(self) -> [u8; 7] {
        let mut ret = [b'#', 0, 0, 0, 0, 0, 0];

        let digit12temp = (self.x * 255.0).floor();
        let digit1 = (digit12temp / 16.0).floor() as u8;
        let digit2 = (digit12temp - (digit1 as f32 * 16.0)) as u8;

        let digit34temp = (self.y * 255.0).floor();
        let digit3 = (digit34temp / 16.0).floor() as u8;
        let digit4 = (digit34temp - (digit3 as f32 * 16.0)) as u8;

        let digit56temp = (self.z * 255.0).floor();
        let digit5 = (digit56temp / 16.0).floor() as u8;
        let digit6 = (digit56temp - (digit5 as f32 * 16.0)) as u8;

        ret[1] = decimal_to_hex(digit1);
        ret[2] = decimal_to_hex(digit2);
        ret[3] = decimal_to_hex(digit3);
        ret[4] = decimal_to_hex(digit4);
        ret[5] = decimal_to_hex(digit5);
        ret[6] = decimal_to_hex(digit6);
        ret
    }

    #[inline]
    pub fn dot(a: Float4, b: Float4) -> f32 {
        a.x * b.x + a.y * b.y + a.z * b.z + a.w * b.w
    }

    #[inline]
    pub fn col(self, col_idx: usize) -> f32 {
        match col_idx {
            0 => self.x,
            1 => self.y,
            2 => self.z,
            3 => self.w,
            _ => unreachable!(),
        }
    }
}

// ============================================================================
// Float4x4
// ============================================================================

/// 4x4 matrix in COLUMN MAJOR order.
#[repr(C)]
#[derive(Clone, Copy)]
pub struct Float4x4 {
    // THIS IS COLUMN MAJOR
    pub _0: Float4,
    pub _1: Float4,
    pub _2: Float4,
    pub _3: Float4,
}

impl Float4x4 {
    pub fn new(_0: Float4, _1: Float4, _2: Float4, _3: Float4) -> Self {
        Float4x4 { _0, _1, _2, _3 }
    }

    pub fn ortho(left: f32, right: f32, bottom: f32, top: f32, near: f32, far: f32) -> Float4x4 {
        let dx = right - left;
        let dy = top - bottom;
        let dz = far - near;

        let tx = -(right + left) / dx;
        let ty = -(top + bottom) / dy;
        let tz = -near / dz;

        Float4x4::new(
            float4(2.0 / dx, 0.0, 0.0, 0.0),
            float4(0.0, 2.0 / dy, 0.0, 0.0),
            float4(0.0, 0.0, 1.0 / dz, 0.0), // Adjusted the Z-scale term
            float4(tx, ty, tz, 1.0),
        )
    }

    pub fn perspective(fov_y_radians: f32, aspect_ratio: f32, near: f32, far: f32) -> Float4x4 {
        let tan_half_fovy = (fov_y_radians / 2.0).tan();

        let mut result = Float4x4::new(
            float4(0.0, 0.0, 0.0, 0.0),
            float4(0.0, 0.0, 0.0, 0.0),
            float4(0.0, 0.0, 0.0, 0.0),
            float4(0.0, 0.0, 0.0, 0.0),
        );

        result._0.x = 1.0 / (aspect_ratio * tan_half_fovy);
        result._1.y = 1.0 / tan_half_fovy;

        // This is where it's different for Metal's requirements:
        result._2.z = far / (far - near); // Scale for [0, 1] depth range
        result._2.w = 1.0;

        result._3.z = -(far * near) / (far - near); // Translation term
        result._3.w = 0.0;

        result
    }

    pub fn scale_by(s: f32) -> Float4x4 {
        Float4x4::new(
            Float4::new(s, 0.0, 0.0, 0.0),
            Float4::new(0.0, s, 0.0, 0.0),
            Float4::new(0.0, 0.0, s, 0.0),
            Float4::new(0.0, 0.0, 0.0, 1.0),
        )
    }

    pub fn rotation_about(axis: Float3, angle_radians: f32) -> Float4x4 {
        let x = axis.x;
        let y = axis.y;
        let z = axis.z;
        let c = angle_radians.cos();
        let s = angle_radians.sin();
        let t = 1.0 - c;
        Float4x4::new(
            Float4::new(t * x * x + c, t * x * y + z * s, t * x * z - y * s, 0.0),
            Float4::new(t * x * y - z * s, t * y * y + c, t * y * z + x * s, 0.0),
            Float4::new(t * x * z + y * s, t * y * z - x * s, t * z * z + c, 0.0),
            Float4::new(0.0, 0.0, 0.0, 1.0),
        )
    }

    pub fn translation_by(t: Float3) -> Float4x4 {
        Float4x4::new(
            Float4::new(1.0, 0.0, 0.0, 0.0),
            Float4::new(0.0, 1.0, 0.0, 0.0),
            Float4::new(0.0, 0.0, 1.0, 0.0),
            Float4::new(t.x, t.y, t.z, 1.0),
        )
    }

    pub fn col(&self, col_idx: usize) -> &Float4 {
        match col_idx {
            0 => &self._0,
            1 => &self._1,
            2 => &self._2,
            3 => &self._3,
            _ => unreachable!(),
        }
    }

    pub fn row(&self, row_idx: usize) -> Float4 {
        match row_idx {
            0 => Float4 {
                x: self.col(0).x,
                y: self.col(1).x,
                z: self.col(2).x,
                w: self.col(3).x,
            },
            1 => Float4 {
                x: self.col(0).y,
                y: self.col(1).y,
                z: self.col(2).y,
                w: self.col(3).y,
            },
            2 => Float4 {
                x: self.col(0).z,
                y: self.col(1).z,
                z: self.col(2).z,
                w: self.col(3).z,
            },
            3 => Float4 {
                x: self.col(0).w,
                y: self.col(1).w,
                z: self.col(2).w,
                w: self.col(3).w,
            },
            _ => unreachable!(),
        }
    }

    pub fn mul(&self, other: &Float4x4) -> Float4x4 {
        Float4x4::new(
            Float4::new(
                Float4::dot(*self.col(0), other.row(0)),
                Float4::dot(*self.col(0), other.row(1)),
                Float4::dot(*self.col(0), other.row(2)),
                Float4::dot(*self.col(0), other.row(3)),
            ),
            Float4::new(
                Float4::dot(*self.col(1), other.row(0)),
                Float4::dot(*self.col(1), other.row(1)),
                Float4::dot(*self.col(1), other.row(2)),
                Float4::dot(*self.col(1), other.row(3)),
            ),
            Float4::new(
                Float4::dot(*self.col(2), other.row(0)),
                Float4::dot(*self.col(2), other.row(1)),
                Float4::dot(*self.col(2), other.row(2)),
                Float4::dot(*self.col(2), other.row(3)),
            ),
            Float4::new(
                Float4::dot(*self.col(3), other.row(0)),
                Float4::dot(*self.col(3), other.row(1)),
                Float4::dot(*self.col(3), other.row(2)),
                Float4::dot(*self.col(3), other.row(3)),
            ),
        )
    }

    pub fn mul_f4(&self, vec: Float4) -> Float4 {
        Float4::new(
            Float4::dot(self.row(0), vec),
            Float4::dot(self.row(1), vec),
            Float4::dot(self.row(2), vec),
            Float4::dot(self.row(3), vec),
        )
    }
}

// ============================================================================
// Quat
// ============================================================================

#[derive(Clone, Copy)]
pub struct Quat {
    pub v: Float4,
}

impl Quat {
    const EPSILON: f32 = 0.000001;

    pub fn mul_f(self, scalar: f32) -> Quat {
        Quat {
            v: float4(
                self.v.x * scalar,
                self.v.y * scalar,
                self.v.z * scalar,
                self.v.w * scalar,
            ),
        }
    }

    pub fn add(self, other: Quat) -> Quat {
        Quat { v: self.v.add(other.v) }
    }

    pub fn dot(self, other: Quat) -> f32 {
        Float4::dot(self.v, other.v)
    }

    pub fn norm(mut self) -> Quat {
        let lensq = self.v.x * self.v.x + self.v.y * self.v.y + self.v.z * self.v.z + self.v.w * self.v.w;
        if lensq < Quat::EPSILON {
            return self;
        }
        let i_len = 1.0 / lensq.sqrt();

        self.v.x *= i_len;
        self.v.y *= i_len;
        self.v.z *= i_len;
        self.v.w *= i_len;
        self
    }

    pub fn mix(from: Quat, to: Quat, t: f32) -> Quat {
        from.mul_f(1.0 - t).add(to.mul_f(t))
    }

    pub fn interpolate(a: Quat, b: Quat, t: f32) -> Quat {
        let mut result = Quat::mix(a, b, t);
        if Quat::dot(a, b) < 0.0 {
            result = Quat::mix(a, b.mul_f(-1.0), t);
        }
        result = result.norm();
        result
    }

    pub fn hermite(t: f32, p1: Quat, s1: Quat, p2: Quat, s2: Quat) -> Quat {
        hermite_generic(t, p1, s1, p2, s2)
    }

    /// Rotate a 3D point by this quaternion.
    /// Uses: p' = v + 2w * cross(q, v) + 2 * cross(q, cross(q, v))
    pub fn rotate_point(self, p: Float3) -> Float3 {
        let q = float3(self.v.x, self.v.y, self.v.z);
        let t = Float3::cross(q, p).mul_f(2.0);
        p.add(t.mul_f(self.v.w)).add(Float3::cross(q, t))
    }
}

impl Default for Quat {
    fn default() -> Self {
        Quat {
            v: float4(0.0, 0.0, 0.0, 1.0),
        }
    }
}

// ============================================================================
// Generic hermite interpolation
// ============================================================================

/// Trait for types that support hermite interpolation.
pub trait Hermite: Copy {
    fn mul_f(self, f: f32) -> Self;
    fn add(self, other: Self) -> Self;
}

impl Hermite for Scalar {
    fn mul_f(self, f: f32) -> Self { Scalar::mul_f(self, f) }
    fn add(self, other: Self) -> Self { Scalar::add(self, other) }
}

impl Hermite for Float2 {
    fn mul_f(self, f: f32) -> Self { Float2::mul_f(self, f) }
    fn add(self, other: Self) -> Self { Float2::add(self, other) }
}

impl Hermite for Float3 {
    fn mul_f(self, f: f32) -> Self { Float3::mul_f(self, f) }
    fn add(self, other: Self) -> Self { Float3::add(self, other) }
}

impl Hermite for Float4 {
    fn mul_f(self, f: f32) -> Self { Float4::mul_f(self, f) }
    fn add(self, other: Self) -> Self { Float4::add(self, other) }
}

impl Hermite for Quat {
    fn mul_f(self, f: f32) -> Self { Quat::mul_f(self, f) }
    fn add(self, other: Self) -> Self { Quat::add(self, other) }
}

fn hermite_generic<T: Hermite>(t: f32, p1: T, s1: T, p2: T, s2: T) -> T {
    let tt = t * t;
    let ttt = tt * t;

    let h1 = 2.0 * ttt - 3.0 * tt + 1.0;
    let h2 = -2.0 * ttt + 3.0 * tt;
    let h3 = ttt - 2.0 * tt + t;
    let h4 = ttt - tt;

    //   float result = p1 * h1 + p2 * h2 + s1 * h3 + s2 * h4;
    p1.mul_f(h1).add(p2.mul_f(h2)).add(s1.mul_f(h3)).add(s2.mul_f(h4))
}

// ============================================================================
// Hex conversion helpers
// ============================================================================

fn hex_to_decimal(hex: u8) -> f32 {
    match hex {
        b'0' => 0.0,
        b'1' => 1.0,
        b'2' => 2.0,
        b'3' => 3.0,
        b'4' => 4.0,
        b'5' => 5.0,
        b'6' => 6.0,
        b'7' => 7.0,
        b'8' => 8.0,
        b'9' => 9.0,
        b'A' | b'a' => 10.0,
        b'B' | b'b' => 11.0,
        b'C' | b'c' => 12.0,
        b'D' | b'd' => 13.0,
        b'E' | b'e' => 14.0,
        b'F' | b'f' => 15.0,
        _ => unreachable!(),
    }
}

fn decimal_to_hex(dec: u8) -> u8 {
    match dec {
        0 => b'0',
        1 => b'1',
        2 => b'2',
        3 => b'3',
        4 => b'4',
        5 => b'5',
        6 => b'6',
        7 => b'7',
        8 => b'8',
        9 => b'9',
        10 => b'A',
        11 => b'B',
        12 => b'C',
        13 => b'D',
        14 => b'E',
        15 => b'F',
        _ => unreachable!(),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn test_hex_conversion() {
        let hex_str = "#BB9AF7";
        let color = hex4(hex_str);
        let back_to_hex = color.to_hex();
        assert_eq!(hex_str.as_bytes(), &back_to_hex);
    }
}
