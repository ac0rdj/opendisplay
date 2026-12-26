//! A drawn page to encode: paper grain, ink lines, shading and lettering, as
//! hard on a video codec as a real canvas. The same on every run.

/// Packed BGRA.
pub struct Image {
    pub width: usize,
    pub height: usize,
    pub pixels: Vec<u32>,
}

struct Random(u32);

impl Random {
    fn next(&mut self) -> f32 {
        self.0 ^= self.0 << 13;
        self.0 ^= self.0 >> 17;
        self.0 ^= self.0 << 5;
        (self.0 >> 8) as f32 / (1u32 << 24) as f32
    }
}

fn blend(under: u32, over: [f32; 3], alpha: f32) -> u32 {
    let mix = |shift: u32, c: f32| {
        let u = (under >> shift & 0xff) as f32;
        ((u + (c - u) * alpha).clamp(0.0, 255.0) as u32) << shift
    };
    0xff00_0000 | mix(16, over[0]) | mix(8, over[1]) | mix(0, over[2])
}

impl Image {
    /// A soft-edged dab, the building block of every line.
    fn dab(&mut self, x: f32, y: f32, radius: f32, color: [f32; 3], strength: f32) {
        let reach = radius + 1.0;
        let columns = (x - reach).max(0.0) as usize..((x + reach) as usize + 1).min(self.width);
        for py in (y - reach).max(0.0) as usize..((y + reach) as usize + 1).min(self.height) {
            for px in columns.clone() {
                let d = ((px as f32 - x).powi(2) + (py as f32 - y).powi(2)).sqrt();
                let cover = (radius + 0.5 - d).clamp(0.0, 1.0) * strength;
                if cover > 0.0 {
                    let p = &mut self.pixels[py * self.width + px];
                    *p = blend(*p, color, cover);
                }
            }
        }
    }

    pub fn drawing(width: usize, height: usize) -> Self {
        let mut r = Random(0x5eed_1234);
        let pixels = (0..width * height)
            .map(|i| {
                let (x, y) = ((i % width) as f32, (i / width) as f32);
                // Watercolour washes under paper grain.
                let wash = ((x / 310.0).sin() + (y / 270.0).cos()) * 18.0;
                let grain = r.next() * 6.0 - 3.0;
                let c = |v: f32| (v + grain).clamp(0.0, 255.0) as u32;
                0xff00_0000 | c(228.0 + wash) << 16 | c(222.0 + wash * 0.4) << 8 | c(210.0 - wash)
            })
            .collect();
        let mut image = Self {
            width,
            height,
            pixels,
        };
        for line in 0..700 {
            let (mut x, mut y) = (r.next() * width as f32, r.next() * height as f32);
            let mut heading = r.next() * std::f32::consts::TAU;
            let turn = (r.next() - 0.5) * 0.05;
            let color = if line % 5 == 0 {
                [170.0 * r.next(), 60.0, 160.0 * r.next()]
            } else {
                [25.0, 22.0, 30.0]
            };
            let steps = 100 + (r.next() * 400.0) as usize;
            for step in 0..steps {
                let taper = (step as f32 / steps as f32 * std::f32::consts::PI).sin();
                image.dab(x, y, 0.5 + taper * 2.2, color, 0.9);
                heading += turn;
                x += heading.cos() * 1.5;
                y += heading.sin() * 1.5;
            }
        }
        // Lettering: small marks in lines, like a page of text.
        for row in 0..height / 160 {
            for column in 0..90 {
                let (x, y) = (60.0 + column as f32 * 9.0, 60.0 + row as f32 * 160.0);
                for _ in 0..3 {
                    let (dx, dy) = (r.next() * 6.0, r.next() * 10.0);
                    for t in 0..6 {
                        image.dab(x + dx, y + dy * t as f32 / 6.0, 0.6, [20.0; 3], 1.0);
                    }
                }
            }
        }
        image
    }
}
