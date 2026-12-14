package zx.azenith.ui.component

import android.provider.Settings
import androidx.compose.animation.core.LinearEasing
import androidx.compose.animation.core.RepeatMode
import androidx.compose.animation.core.animateFloat
import androidx.compose.animation.core.infiniteRepeatable
import androidx.compose.animation.core.rememberInfiniteTransition
import androidx.compose.animation.core.tween
import androidx.compose.foundation.Canvas
import androidx.compose.runtime.Composable
import androidx.compose.runtime.State
import androidx.compose.runtime.remember
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.Path
import androidx.compose.ui.platform.LocalContext
import kotlin.math.PI
import kotlin.math.abs
import kotlin.math.cos
import kotlin.math.floor
import kotlin.math.pow
import kotlin.math.sin
import kotlin.math.sqrt

private const val BADGE_POINTS = 96
private const val STEP_MS = 3000
private const val HOLD_FRACTION = 2f / 3f

private fun polygonRadius(sides: Int, t: Double): Double {
    val seg = 2 * PI / sides
    val ph = ((t + PI / 2) % seg + seg) % seg - seg / 2
    return cos(seg / 2) / cos(ph)
}

private fun smoothed(a: DoubleArray, w: Int): DoubleArray {
    val n = a.size
    return DoubleArray(n) { i ->
        var s = 0.0
        for (k in -w..w) s += a[(i + k + n) % n]
        s / (2 * w + 1)
    }
}

private fun normalized(a: DoubleArray): FloatArray {
    val m = a.maxOrNull() ?: 1.0
    return FloatArray(a.size) { (a[it] / m).toFloat() }
}

private fun morphEase(x: Float): Float =
    if (x < 0.5f) 4f * x * x * x else 1f - (-2f * x + 2f).pow(3) / 2f

/** Gear, oval, blunt triangle, squircle, 6-point star, blunt pentagon, 4-point sparkle, capsule. */
private val BADGE_SHAPES: List<FloatArray> by lazy {
    val tau = 2 * PI
    fun shape(smooth: Int = 0, f: (Double) -> Double): FloatArray {
        var r = DoubleArray(BADGE_POINTS) { f(it.toDouble() / BADGE_POINTS * tau) }
        if (smooth > 0) r = smoothed(r, smooth)
        return normalized(r)
    }
    listOf(
        shape { 1 + 0.09 * cos(10 * it) },
        shape { val a = 1.0; val b = 0.72; a * b / sqrt((b * cos(it)).pow(2) + (a * sin(it)).pow(2)) },
        shape(5) { polygonRadius(3, it) },
        shape { (abs(cos(it)).pow(4) + abs(sin(it)).pow(4)).pow(-0.25) },
        shape { 1 + 0.2 * cos(6 * it) },
        shape(5) { polygonRadius(5, it) },
        shape { 1 + 0.22 * cos(4 * it) },
        shape { (abs(cos(it)).pow(3) + (abs(sin(it)) / 0.62).pow(3)).pow(-1.0 / 3) }
    )
}

/**
 * Filled badge that morphs through [BADGE_SHAPES] while rotating. One infinite float drives
 * everything and is only read in the draw phase, so it never recomposes. If the system
 * animator scale is 0 the badge stays on the first shape and nothing runs.
 * [phase] offsets the shape sequence; a non-zero phase also spins the other way.
 */
@Composable
fun MorphBadge(modifier: Modifier, color: Color, phase: Int = 0) {
    val context = LocalContext.current
    val animated = remember {
        Settings.Global.getFloat(context.contentResolver, Settings.Global.ANIMATOR_DURATION_SCALE, 1f) > 0f
    }
    val shapes = BADGE_SHAPES
    val count = shapes.size
    val steps: State<Float>? = if (animated) {
        rememberInfiniteTransition(label = "morphBadge").animateFloat(
            initialValue = 0f,
            targetValue = count.toFloat(),
            animationSpec = infiniteRepeatable(
                animation = tween(durationMillis = STEP_MS * count, easing = LinearEasing),
                repeatMode = RepeatMode.Restart
            ),
            label = "morphBadgeSteps"
        )
    } else null
    val path = remember { Path() }

    Canvas(modifier = modifier) {
        val s = steps?.value ?: 0f
        val pos = s + phase
        val whole = floor(pos)
        val i = whole.toInt()
        val frac = pos - whole
        val a = shapes[((i % count) + count) % count]
        val b = shapes[(((i + 1) % count) + count) % count]
        val e = morphEase(((frac - HOLD_FRACTION) / (1f - HOLD_FRACTION)).coerceIn(0f, 1f))
        val turn = if (phase == 0) s else -s
        val rotation = turn * 90f * PI.toFloat() / 180f   // 90 degrees per step, 720 per cycle: seamless loop
        val radius = size.minDimension / 2f * 0.96f
        val cx = center.x
        val cy = center.y
        path.rewind()
        for (k in 0 until BADGE_POINTS) {
            val r = a[k] + (b[k] - a[k]) * e
            val th = k.toFloat() / BADGE_POINTS * (2f * PI.toFloat()) + rotation
            val x = cx + radius * r * cos(th)
            val y = cy + radius * r * sin(th)
            if (k == 0) path.moveTo(x, y) else path.lineTo(x, y)
        }
        path.close()
        drawPath(path, color)
    }
}
