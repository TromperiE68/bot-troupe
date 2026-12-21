import SwiftUI

// Exact 24x24 vector path geometry adapted from `lobehub/lobe-icons` (MIT License):
// - Claude: claude-color.svg
// - Cursor: cursor.svg
// - Gemini: gemini-color.svg
// - OpenCode: opencode.svg
//
// Source license: https://github.com/lobehub/lobe-icons/blob/master/LICENSE
//
// MIT License
// Copyright (c) 2023 LobeHub
//
// Permission is hereby granted, free of charge, to any person obtaining a copy
// of this software and associated documentation files (the "Software"), to deal
// in the Software without restriction, including without limitation the rights
// to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
// copies of the Software, and to permit persons to whom the Software is
// furnished to do so, subject to the following conditions:
//
// The above copyright notice and this permission notice shall be included in all
// copies or substantial portions of the Software.
//
// THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
// IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
// FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
// AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
// LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
// OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
// SOFTWARE.
//
// Third-party brand marks remain the property of their respective owners.
// Used solely as local visual identifiers when no native `.app` icon is installed on macOS.

enum HarnessBrandPath {
    static func build(in rect: CGRect, build: (inout Path, (CGFloat, CGFloat) -> CGPoint) -> Void) -> Path {
        let s = min(rect.width, rect.height) / 24.0
        let ox = rect.midX - 12.0 * s
        let oy = rect.midY - 12.0 * s
        var path = Path()
        build(&path) { x, y in
            CGPoint(x: ox + x * s, y: oy + y * s)
        }
        return path
    }
}

struct ClaudeColorShape: Shape {
    func path(in rect: CGRect) -> Path {
        HarnessBrandPath.build(in: rect) { p, pt in
            p.move(to: pt(4.709, 15.955))
            p.addLine(to: pt(9.429, 13.308))
            p.addLine(to: pt(9.509, 13.078))
            p.addLine(to: pt(9.429, 12.950))
            p.addLine(to: pt(9.200, 12.950))
            p.addLine(to: pt(8.410, 12.902))
            p.addLine(to: pt(5.712, 12.829))
            p.addLine(to: pt(3.373, 12.732))
            p.addLine(to: pt(1.107, 12.610))
            p.addLine(to: pt(0.536, 12.489))
            p.addLine(to: pt(0.000, 11.784))
            p.addLine(to: pt(0.055, 11.432))
            p.addLine(to: pt(0.535, 11.111))
            p.addLine(to: pt(1.221, 11.171))
            p.addLine(to: pt(2.741, 11.274))
            p.addLine(to: pt(5.019, 11.432))
            p.addLine(to: pt(6.671, 11.529))
            p.addLine(to: pt(9.120, 11.784))
            p.addLine(to: pt(9.509, 11.784))
            p.addLine(to: pt(9.564, 11.627))
            p.addLine(to: pt(9.430, 11.529))
            p.addLine(to: pt(9.327, 11.432))
            p.addLine(to: pt(6.969, 9.836))
            p.addLine(to: pt(4.417, 8.148))
            p.addLine(to: pt(3.081, 7.176))
            p.addLine(to: pt(2.357, 6.685))
            p.addLine(to: pt(1.993, 6.223))
            p.addLine(to: pt(1.835, 5.215))
            p.addLine(to: pt(2.491, 4.493))
            p.addLine(to: pt(3.372, 4.553))
            p.addLine(to: pt(3.597, 4.614))
            p.addLine(to: pt(4.490, 5.300))
            p.addLine(to: pt(6.398, 6.776))
            p.addLine(to: pt(8.889, 8.609))
            p.addLine(to: pt(9.254, 8.913))
            p.addLine(to: pt(9.399, 8.810))
            p.addLine(to: pt(9.418, 8.737))
            p.addLine(to: pt(9.254, 8.463))
            p.addLine(to: pt(7.899, 6.017))
            p.addLine(to: pt(6.453, 3.527))
            p.addLine(to: pt(5.809, 2.495))
            p.addLine(to: pt(5.639, 1.876))
            p.addCurve(to: pt(5.535, 1.147), control1: pt(5.574, 1.638), control2: pt(5.539, 1.393))
            p.addLine(to: pt(6.283, 0.134))
            p.addLine(to: pt(6.696, 0.000))
            p.addLine(to: pt(7.692, 0.134))
            p.addLine(to: pt(8.112, 0.498))
            p.addLine(to: pt(8.732, 1.912))
            p.addLine(to: pt(9.734, 4.141))
            p.addLine(to: pt(11.289, 7.171))
            p.addLine(to: pt(11.745, 8.069))
            p.addLine(to: pt(11.988, 8.901))
            p.addLine(to: pt(12.079, 9.156))
            p.addLine(to: pt(12.237, 9.156))
            p.addLine(to: pt(12.237, 9.010))
            p.addLine(to: pt(12.365, 7.304))
            p.addLine(to: pt(12.602, 5.209))
            p.addLine(to: pt(12.832, 2.514))
            p.addLine(to: pt(12.912, 1.754))
            p.addLine(to: pt(13.288, 0.844))
            p.addLine(to: pt(14.035, 0.352))
            p.addLine(to: pt(14.619, 0.632))
            p.addLine(to: pt(15.099, 1.317))
            p.addLine(to: pt(15.032, 1.761))
            p.addLine(to: pt(14.746, 3.612))
            p.addLine(to: pt(14.187, 6.515))
            p.addLine(to: pt(13.823, 8.457))
            p.addLine(to: pt(14.035, 8.457))
            p.addLine(to: pt(14.278, 8.215))
            p.addLine(to: pt(15.263, 6.909))
            p.addLine(to: pt(16.915, 4.845))
            p.addLine(to: pt(17.645, 4.025))
            p.addLine(to: pt(18.495, 3.121))
            p.addLine(to: pt(19.042, 2.690))
            p.addLine(to: pt(20.075, 2.690))
            p.addLine(to: pt(20.835, 3.819))
            p.addLine(to: pt(20.495, 4.985))
            p.addLine(to: pt(19.431, 6.332))
            p.addLine(to: pt(18.550, 7.474))
            p.addLine(to: pt(17.286, 9.174))
            p.addLine(to: pt(16.496, 10.534))
            p.addLine(to: pt(16.569, 10.644))
            p.addLine(to: pt(16.757, 10.624))
            p.addLine(to: pt(19.613, 10.018))
            p.addLine(to: pt(21.156, 9.738))
            p.addLine(to: pt(22.997, 9.423))
            p.addLine(to: pt(23.830, 9.811))
            p.addLine(to: pt(23.921, 10.206))
            p.addLine(to: pt(23.593, 11.013))
            p.addLine(to: pt(21.624, 11.499))
            p.addLine(to: pt(19.315, 11.961))
            p.addLine(to: pt(15.876, 12.774))
            p.addLine(to: pt(15.834, 12.804))
            p.addLine(to: pt(15.883, 12.865))
            p.addLine(to: pt(17.432, 13.011))
            p.addLine(to: pt(18.094, 13.047))
            p.addLine(to: pt(19.716, 13.047))
            p.addLine(to: pt(22.736, 13.272))
            p.addLine(to: pt(23.526, 13.794))
            p.addLine(to: pt(24.000, 14.432))
            p.addLine(to: pt(23.921, 14.917))
            p.addLine(to: pt(22.706, 15.537))
            p.addLine(to: pt(21.066, 15.148))
            p.addLine(to: pt(17.237, 14.238))
            p.addLine(to: pt(15.925, 13.909))
            p.addLine(to: pt(15.743, 13.909))
            p.addLine(to: pt(15.743, 14.019))
            p.addLine(to: pt(16.836, 15.087))
            p.addLine(to: pt(18.842, 16.897))
            p.addLine(to: pt(21.351, 19.227))
            p.addLine(to: pt(21.478, 19.805))
            p.addLine(to: pt(21.156, 20.260))
            p.addLine(to: pt(20.816, 20.211))
            p.addLine(to: pt(18.611, 18.554))
            p.addLine(to: pt(17.760, 17.807))
            p.addLine(to: pt(15.834, 16.187))
            p.addLine(to: pt(15.706, 16.187))
            p.addLine(to: pt(15.706, 16.357))
            p.addLine(to: pt(16.150, 17.006))
            p.addLine(to: pt(18.495, 20.527))
            p.addLine(to: pt(18.617, 21.607))
            p.addLine(to: pt(18.447, 21.960))
            p.addLine(to: pt(17.839, 22.173))
            p.addLine(to: pt(17.171, 22.051))
            p.addLine(to: pt(15.797, 20.126))
            p.addLine(to: pt(14.382, 17.959))
            p.addLine(to: pt(13.239, 16.016))
            p.addLine(to: pt(13.099, 16.096))
            p.addLine(to: pt(12.425, 23.350))
            p.addLine(to: pt(12.109, 23.720))
            p.addLine(to: pt(11.380, 24.000))
            p.addLine(to: pt(10.773, 23.539))
            p.addLine(to: pt(10.451, 22.792))
            p.addLine(to: pt(10.773, 21.316))
            p.addLine(to: pt(11.162, 19.392))
            p.addLine(to: pt(11.477, 17.862))
            p.addLine(to: pt(11.763, 15.962))
            p.addLine(to: pt(11.933, 15.330))
            p.addLine(to: pt(11.921, 15.288))
            p.addLine(to: pt(11.781, 15.306))
            p.addLine(to: pt(10.347, 17.273))
            p.addLine(to: pt(8.167, 20.218))
            p.addLine(to: pt(6.441, 22.063))
            p.addLine(to: pt(6.027, 22.227))
            p.addLine(to: pt(5.310, 21.857))
            p.addLine(to: pt(5.377, 21.195))
            p.addLine(to: pt(5.778, 20.606))
            p.addLine(to: pt(8.166, 17.570))
            p.addLine(to: pt(9.606, 15.688))
            p.addLine(to: pt(10.536, 14.602))
            p.addLine(to: pt(10.530, 14.444))
            p.addLine(to: pt(10.475, 14.444))
            p.addLine(to: pt(4.132, 18.560))
            p.addLine(to: pt(3.002, 18.706))
            p.addLine(to: pt(2.515, 18.250))
            p.addLine(to: pt(2.576, 17.504))
            p.addLine(to: pt(2.807, 17.261))
            p.addLine(to: pt(4.715, 15.949))
            p.addLine(to: pt(4.709, 15.955))
            p.closeSubpath()
        }
    }
}

struct CursorBrandShape: Shape {
    func path(in rect: CGRect) -> Path {
        HarnessBrandPath.build(in: rect) { p, pt in
            p.move(to: pt(22.106, 5.680))
            p.addLine(to: pt(12.500, 0.135))
            p.addCurve(to: pt(11.502, 0.135), control1: pt(12.192, -0.043), control2: pt(11.810, -0.043))
            p.addLine(to: pt(1.893, 5.680))
            p.addCurve(to: pt(1.474, 6.406), control1: pt(1.634, 5.830), control2: pt(1.474, 6.107))
            p.addLine(to: pt(1.474, 17.592))
            p.addCurve(to: pt(1.894, 18.319), control1: pt(1.474, 17.892), control2: pt(1.634, 18.169))
            p.addLine(to: pt(11.501, 23.866))
            p.addCurve(to: pt(12.499, 23.866), control1: pt(11.809, 24.044), control2: pt(12.191, 24.044))
            p.addLine(to: pt(22.107, 18.319))
            p.addCurve(to: pt(22.527, 17.592), control1: pt(22.366, 18.169), control2: pt(22.527, 17.892))
            p.addLine(to: pt(22.527, 6.407))
            p.addCurve(to: pt(22.107, 5.681), control1: pt(22.526, 6.108), control2: pt(22.366, 5.831))
            p.closeSubpath()
            p.move(to: pt(21.503, 6.856))
            p.addLine(to: pt(12.228, 22.920))
            p.addCurve(to: pt(12.000, 22.859), control1: pt(12.165, 23.028), control2: pt(12.000, 22.984))
            p.addLine(to: pt(12.000, 12.340))
            p.addCurve(to: pt(11.705, 11.830), control1: pt(12.000, 12.130), control2: pt(11.887, 11.935))
            p.addLine(to: pt(2.595, 6.570))
            p.addCurve(to: pt(2.657, 6.342), control1: pt(2.488, 6.508), control2: pt(2.532, 6.342))
            p.addLine(to: pt(21.207, 6.342))
            p.addCurve(to: pt(21.503, 6.856), control1: pt(21.471, 6.342), control2: pt(21.635, 6.628))
            p.closeSubpath()
        }
    }
}

struct GeminiColorShape: Shape {
    func path(in rect: CGRect) -> Path {
        HarnessBrandPath.build(in: rect) { p, pt in
            p.move(to: pt(20.616, 10.835))
            p.addCurve(to: pt(16.166, 7.834), control1: pt(18.955, 10.128), control2: pt(17.444, 9.109))
            p.addCurve(to: pt(12.488, 1.382), control1: pt(14.386, 6.050), control2: pt(13.116, 3.822))
            p.addCurve(to: pt(12.000, 1.003), control1: pt(12.432, 1.160), control2: pt(12.230, 1.003))
            p.addCurve(to: pt(11.513, 1.382), control1: pt(11.771, 1.003), control2: pt(11.569, 1.160))
            p.addCurve(to: pt(7.834, 7.834), control1: pt(10.884, 3.822), control2: pt(9.613, 6.050))
            p.addCurve(to: pt(3.384, 10.835), control1: pt(6.556, 9.109), control2: pt(5.045, 10.128))
            p.addCurve(to: pt(1.382, 11.513), control1: pt(2.734, 11.115), control2: pt(2.066, 11.340))
            p.addCurve(to: pt(1.000, 12.001), control1: pt(1.158, 11.568), control2: pt(1.000, 11.770))
            p.addCurve(to: pt(1.382, 12.488), control1: pt(1.000, 12.231), control2: pt(1.158, 12.433))
            p.addCurve(to: pt(3.384, 13.165), control1: pt(2.066, 12.660), control2: pt(2.732, 12.885))
            p.addCurve(to: pt(7.834, 16.166), control1: pt(5.045, 13.872), control2: pt(6.556, 14.891))
            p.addCurve(to: pt(11.513, 22.619), control1: pt(9.614, 17.950), control2: pt(10.885, 20.178))
            p.addCurve(to: pt(12.000, 23.001), control1: pt(11.568, 22.843), control2: pt(11.770, 23.001))
            p.addCurve(to: pt(12.488, 22.619), control1: pt(12.231, 23.001), control2: pt(12.433, 22.843))
            p.addCurve(to: pt(13.165, 20.616), control1: pt(12.660, 21.934), control2: pt(12.885, 21.268))
            p.addCurve(to: pt(16.166, 16.166), control1: pt(13.872, 18.955), control2: pt(14.891, 17.444))
            p.addCurve(to: pt(22.619, 12.488), control1: pt(17.950, 14.386), control2: pt(20.178, 13.116))
            p.addCurve(to: pt(22.998, 12.000), control1: pt(22.841, 12.432), control2: pt(22.998, 12.230))
            p.addCurve(to: pt(22.619, 11.513), control1: pt(22.998, 11.771), control2: pt(22.841, 11.569))
            p.addCurve(to: pt(20.616, 10.835), control1: pt(21.934, 11.341), control2: pt(21.265, 11.114))
            p.closeSubpath()
        }
    }
}

struct OpenCodeBrandShape: Shape {
    func path(in rect: CGRect) -> Path {
        HarnessBrandPath.build(in: rect) { p, pt in
            p.move(to: pt(16.000, 6.000))
            p.addLine(to: pt(8.000, 6.000))
            p.addLine(to: pt(8.000, 18.000))
            p.addLine(to: pt(16.000, 18.000))
            p.addLine(to: pt(16.000, 6.000))
            p.closeSubpath()
            p.move(to: pt(20.000, 22.000))
            p.addLine(to: pt(4.000, 22.000))
            p.addLine(to: pt(4.000, 2.000))
            p.addLine(to: pt(20.000, 2.000))
            p.addLine(to: pt(20.000, 22.000))
            p.closeSubpath()
        }
    }
}
