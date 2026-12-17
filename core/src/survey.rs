//! Room Map: estimates signal between measured points with a Gaussian process, a method that also
//! knows how unsure it is. Places it cannot speak for are left blank.
use serde::{Deserialize, Serialize};

#[derive(Debug, Clone, Copy, Serialize, Deserialize)]
pub struct Point { pub x: f64, pub y: f64, pub rssi: f64 }

#[derive(Debug, Clone, Serialize)]
pub struct Map {
    pub nx: usize,
    pub ny: usize,
    /// Row-major signal, dBm.
    pub values: Vec<f64>,
    /// 0..1. Zero means "not measured here": draw nothing.
    pub trust: Vec<f64>,
    /// Typical error in dB, found by hiding each point and predicting it from the rest.
    pub typical_error: Option<f64>,
    pub covered: f64,
    pub weak: f64,
}

/// In-place Cholesky of a row-major n*n matrix. `None` if not positive definite.
fn cholesky(a: &mut [f64], n: usize) -> Option<()> {
    for j in 0..n {
        for i in j..n {
            let mut s = a[i * n + j];
            for k in 0..j { s -= a[i * n + k] * a[j * n + k]; }
            if i == j {
                if s <= 1e-10 { return None; }
                a[j * n + j] = s.sqrt();
            } else {
                a[i * n + j] = s / a[j * n + j];
            }
        }
    }
    Some(())
}
fn solve(l: &[f64], n: usize, b: &[f64]) -> Vec<f64> {
    let mut x = b.to_vec();
    for i in 0..n { for k in 0..i { x[i] -= l[i * n + k] * x[k]; } x[i] /= l[i * n + i]; }
    for i in (0..n).rev() { for k in i + 1..n { x[i] -= l[k * n + i] * x[k]; } x[i] /= l[i * n + i]; }
    x
}

struct Model<'a> { pts: &'a [Point], mean: f64, alpha: Vec<f64>, inv: Vec<f64>, scale: f64, len: f64 }

/// Matern-3/2: smooth, but allows the sharper drops that walls cause.
fn kernel(d: f64, len: f64) -> f64 { let r = 3f64.sqrt() * d / len; (1.0 + r) * (-r).exp() }
fn dist(a: (f64, f64), b: (f64, f64)) -> f64 { ((a.0 - b.0).powi(2) + (a.1 - b.1).powi(2)).sqrt() }

impl<'a> Model<'a> {
    /// Returns the model and its hide-one-point errors.
    fn fit(pts: &'a [Point], len: f64, noise: f64) -> Option<(Self, Vec<f64>)> {
        let n = pts.len();
        let mut k = vec![0.0; n * n];
        for i in 0..n { for j in 0..n {
            k[i * n + j] = kernel(dist((pts[i].x, pts[i].y), (pts[j].x, pts[j].y)), len) + if i == j { noise } else { 0.0 };
        } }
        cholesky(&mut k, n)?;
        let mut inv = vec![0.0; n * n];
        for c in 0..n {
            let mut e = vec![0.0; n];
            e[c] = 1.0;
            for (r, v) in solve(&k, n, &e).into_iter().enumerate() { inv[r * n + c] = v; }
        }
        // Best constant level given the correlations.
        let w: Vec<f64> = (0..n).map(|i| inv[i * n..(i + 1) * n].iter().sum()).collect();
        let total: f64 = w.iter().sum();
        let mean = w.iter().zip(pts).map(|(w, p)| w * p.rssi).sum::<f64>() / total;
        let y: Vec<f64> = pts.iter().map(|p| p.rssi - mean).collect();
        let alpha = solve(&k, n, &y);
        let scale = (y.iter().zip(&alpha).map(|(a, b)| a * b).sum::<f64>() / n as f64).max(1.0);
        // Closed form for leaving one out, with the level re-estimated each time.
        let errs = (0..n).map(|i| {
            let q = inv[i * n + i] - w[i] * w[i] / total;
            if q > 1e-9 { alpha[i] / q } else { pts[i].rssi - mean }
        }).collect();
        Some((Model { pts, mean, alpha, inv, scale, len }, errs))
    }
    fn at(&self, x: f64, y: f64) -> (f64, f64) {
        let n = self.pts.len();
        let k: Vec<f64> = self.pts.iter().map(|p| kernel(dist((p.x, p.y), (x, y)), self.len)).collect();
        let v = self.mean + k.iter().zip(&self.alpha).map(|(a, b)| a * b).sum::<f64>();
        let mut q = 0.0;
        for i in 0..n { let mut r = 0.0; for j in 0..n { r += self.inv[i * n + j] * k[j]; } q += k[i] * r; }
        (v, (self.scale * (1.0 - q)).max(0.0).sqrt())
    }
}

/// `x` runs 0..1 and `y` runs 0..`aspect` (height over width). `reach` is how far one reading speaks for.
pub fn map(pts: &[Point], aspect: f64, nx: usize, reach: f64) -> Map {
    let mut pts: Vec<Point> = pts.iter().copied().filter(|p| p.x.is_finite() && p.y.is_finite() && p.rssi.is_finite()).collect();
    if pts.len() > 250 { pts.drain(..pts.len() - 250); }
    let nx = nx.clamp(4, 200);
    let aspect = if aspect.is_finite() { aspect.clamp(0.1, 10.0) } else { 1.0 };
    let reach = if reach.is_finite() { reach.max(0.02) } else { 0.2 };
    let ny = ((nx as f64 * aspect).round() as usize).clamp(4, 400);
    let blank = Map { nx, ny, values: vec![-100.0; nx * ny], trust: vec![0.0; nx * ny], typical_error: None, covered: 0.0, weak: 0.0 };
    // Let the readings choose how quickly signal changes across this home and how noisy they are.
    let mut best: Option<(f64, Model)> = None;
    let choices: &[f64] = if pts.len() >= 5 { &[0.15, 0.25, 0.4, 0.7, 1.2, 2.0] } else { &[0.4] };
    for len in choices { for noise in if pts.len() >= 5 { &[0.02, 0.08, 0.25][..] } else { &[0.1][..] } {
        if let Some((m, e)) = Model::fit(&pts, *len, *noise) {
            let sq = e.iter().map(|x| x * x).sum::<f64>();
            if best.as_ref().map_or(true, |b| sq < b.0) { best = Some((sq, m)); }
        }
    } }
    let Some((_, model)) = best else { return blank };
    let typical_error = (pts.len() >= 5).then(|| {
        let (_, e) = Model::fit(&pts, model.len, model_noise(&model)).unwrap();
        crate::stats::mean(&e.iter().map(|x| x.abs()).collect::<Vec<_>>())
    }).flatten();

    let (mut values, mut trust) = (Vec::with_capacity(nx * ny), Vec::with_capacity(nx * ny));
    for j in 0..ny { for i in 0..nx {
        let (x, y) = ((i as f64 + 0.5) / nx as f64, (j as f64 + 0.5) / ny as f64 * aspect);
        let (v, sd) = model.at(x, y);
        let near = pts.iter().map(|p| dist((p.x, p.y), (x, y))).fold(f64::MAX, f64::min);
        values.push(v.clamp(-100.0, -10.0));
        // Both must hold: the model is fairly sure, and someone actually stood nearby.
        let close = (1.0 - (near / reach - 0.5).max(0.0) * 2.0).clamp(0.0, 1.0);
        trust.push(close * (1.0 - ((sd - 5.0) / 10.0).clamp(0.0, 0.8)));
    } }
    let seen: Vec<usize> = (0..trust.len()).filter(|&i| trust[i] > 0.25).collect();
    let weak = seen.iter().filter(|&&i| values[i] < -70.0).count();
    Map { nx, ny, typical_error, covered: seen.len() as f64 / trust.len() as f64, weak: if seen.is_empty() { 0.0 } else { weak as f64 / seen.len() as f64 }, values, trust }
}

/// Recover the noise setting from the fitted model, so the error is reported for the same model.
fn model_noise(m: &Model) -> f64 {
    let n = m.pts.len();
    let target = m.inv[0];
    [0.02, 0.08, 0.25, 0.1].into_iter().min_by(|a, b| {
        let d = |x: f64| Model::fit(m.pts, m.len, x).map_or(f64::MAX, |f| (f.0.inv[0] - target).abs() + (n == 0) as u8 as f64);
        d(*a).total_cmp(&d(*b))
    }).unwrap_or(0.1)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::stats::{mean, Rng};

    /// The usual method: inverse distance weighting with power 3.
    fn idw(pts: &[Point], x: f64, y: f64) -> f64 {
        let (mut a, mut b) = (0.0, 0.0);
        for p in pts { let w = dist((p.x, p.y), (x, y)).max(1e-3).powi(-3); a += w * p.rssi; b += w; }
        a / b
    }
    /// A home: distance loss plus walls, each taking a fixed bite out of the signal.
    fn home(r: &mut Rng) -> impl Fn(f64, f64) -> f64 {
        let ap = (r.unit(), r.unit() * 0.8);
        let walls: Vec<(bool, f64, f64)> = (0..3).map(|_| (r.unit() < 0.5, 0.2 + 0.6 * r.unit(), 3.0 + 4.0 * r.unit())).collect();
        move |x, y| {
            let mut s = -36.0 - 30.0 * (1.0 + 10.0 * dist(ap, (x, y))).log10();
            for (vert, at, loss) in &walls {
                let (a, b) = if *vert { (ap.0, x) } else { (ap.1, y) };
                if (a - at) * (b - at) < 0.0 { s -= loss; }
            }
            s
        }
    }

    #[test]
    fn beats_the_usual_method_and_states_its_error_honestly() {
        let mut r = Rng::new(21);
        let (mut ours, mut usual, mut said, mut wins, homes) = (vec![], vec![], vec![], 0, 60);
        for _ in 0..homes {
            let truth = home(&mut r);
            let pts: Vec<Point> = (0..20).map(|_| { let (x, y) = (r.unit(), r.unit() * 0.8); Point { x, y, rssi: truth(x, y) + 3.0 * (r.unit() + r.unit() - 1.0) } }).collect();
            let m = map(&pts, 0.8, 30, 0.25);
            let (mut a, mut b) = (vec![], vec![]);
            for j in 0..m.ny { for i in 0..m.nx {
                let k = j * m.nx + i;
                if m.trust[k] > 0.25 {
                    let (x, y) = ((i as f64 + 0.5) / m.nx as f64, (j as f64 + 0.5) / m.ny as f64 * 0.8);
                    a.push((m.values[k] - truth(x, y)).abs());
                    b.push((idw(&pts, x, y) - truth(x, y)).abs());
                }
            } }
            let (a, b) = (mean(&a).unwrap(), mean(&b).unwrap());
            wins += (a < b) as u32;
            ours.push(a); usual.push(b); said.push(m.typical_error.unwrap());
        }
        let (o, u, s) = (mean(&ours).unwrap(), mean(&usual).unwrap(), mean(&said).unwrap());
        println!("room map error: halcyon {o:.2} dB, usual method {u:.2} dB, better in {wins}/{homes} homes; stated {s:.2} dB");
        assert!(o < u * 0.9 && wins >= 45, "ours {o:.2} usual {u:.2} wins {wins}");
        assert!(o < s * 1.1 && s < o * 2.5, "stated {s:.2} real {o:.2}");
    }

    #[test]
    fn honest_about_the_unknown() {
        let m = map(&[Point { x: 0.1, y: 0.1, rssi: -50.0 }], 1.0, 20, 0.2);
        assert!(m.trust[21] > 0.6 && *m.trust.last().unwrap() == 0.0, "{}", m.trust[21]);
        assert!(m.typical_error.is_none() && m.covered < 0.3);
        assert!(map(&[], 0.7, 20, 0.2).trust.iter().all(|t| *t == 0.0));
        // Same spot many times, and wild input: no crash, sane output.
        let same = vec![Point { x: 0.5, y: 0.5, rssi: -60.0 }; 40];
        assert!(map(&same, 1.0, 20, 0.2).values.iter().all(|v| (-100.0..=-10.0).contains(v)));
        assert!(map(&[Point { x: f64::NAN, y: 0.0, rssi: 1.0 }], f64::NAN, 0, f64::NAN).covered == 0.0);
    }

    #[test]
    fn quick_enough_to_redraw_while_walking() {
        let mut r = Rng::new(3);
        let pts: Vec<Point> = (0..120).map(|_| Point { x: r.unit(), y: r.unit(), rssi: -60.0 + 10.0 * r.unit() }).collect();
        let t = std::time::Instant::now();
        map(&pts, 1.0, 60, 0.2);
        println!("120 points: {:?} (debug build)", t.elapsed());
    }
}
