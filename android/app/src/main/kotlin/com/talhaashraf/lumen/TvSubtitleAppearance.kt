package com.talhaashraf.lumen

import android.app.Activity
import android.app.AlertDialog
import android.content.Context
import android.graphics.Color
import android.graphics.Typeface
import android.widget.ArrayAdapter
import android.widget.LinearLayout
import android.widget.ScrollView
import android.widget.Spinner
import android.widget.TextView
import android.widget.AdapterView
import android.view.View
import androidx.annotation.OptIn
import androidx.media3.common.text.Cue
import androidx.media3.common.util.UnstableApi
import androidx.media3.ui.CaptionStyleCompat
import androidx.media3.ui.SubtitleView
import kotlin.math.roundToInt

@OptIn(UnstableApi::class)
internal class TvSubtitleAppearance(private val activity: Activity) {
    // Shared with the Flutter fallback player. Store strings because Android's
    // legacy Flutter preferences encode Dart integers as longs.
    private val prefs = activity.getSharedPreferences("FlutterSharedPreferences", Context.MODE_PRIVATE)
    private val sizes = listOf("Small", "Medium", "Large", "Extra large")
    private val colors = listOf("White", "Yellow", "Cyan")
    private val boxes = listOf("Clear", "Light", "Dark", "Solid")

    private fun selection(key: String, choices: List<String>, default: String): Int =
        choices.indexOf(prefs.getString("flutter.lumen_tv_sub_$key", default))
            .takeIf { it >= 0 } ?: choices.indexOf(default)

    fun apply(view: SubtitleView?) {
        if (view == null) return
        val scale = listOf(.80f, 1f, 1.25f, 1.6f)[selection("size", sizes, "Medium")]
        val ink = listOf(Color.WHITE, Color.YELLOW, Color.CYAN)[selection("color", colors, "White")]
        val alpha = listOf(0, 64, 153, 255)[selection("box", boxes, "Clear")]
        view.setApplyEmbeddedStyles(false)
        view.setStyle(CaptionStyleCompat(
            ink, Color.argb(alpha, 0, 0, 0), Color.TRANSPARENT,
            CaptionStyleCompat.EDGE_TYPE_OUTLINE, Color.BLACK, Typeface.DEFAULT
        ))
        view.setFractionalTextSize(SubtitleView.DEFAULT_TEXT_SIZE_FRACTION * scale)
    }

    fun show(onChanged: () -> Unit, onDismiss: () -> Unit) {
        fun dp(value: Int) = (value * activity.resources.displayMetrics.density).roundToInt()
        val content = LinearLayout(activity).apply {
            orientation = LinearLayout.VERTICAL
            setPadding(dp(20), dp(8), dp(20), dp(8))
        }
        val preview = SubtitleView(activity).apply {
            setBackgroundColor(0xff53636a.toInt())
            setCues(listOf(Cue.Builder().setText("Subtitle preview").setLine(.5f, Cue.LINE_TYPE_FRACTION)
                .setLineAnchor(Cue.ANCHOR_TYPE_MIDDLE).build()))
        }
        content.addView(preview, LinearLayout.LayoutParams(-1, dp(76)))
        fun update() {
            apply(preview)
            // A short preview area needs its own text scale.
            val scale = listOf(.8f, 1f, 1.25f, 1.6f)[selection("size", sizes, "Medium")]
            preview.setFixedTextSize(android.util.TypedValue.COMPLEX_UNIT_SP, 20f * scale)
            onChanged()
        }
        fun addChoice(title: String, key: String, choices: List<String>, default: String) {
            val row = LinearLayout(activity).apply { gravity = android.view.Gravity.CENTER_VERTICAL }
            val label = TextView(activity).apply { text = title }
            row.addView(label, LinearLayout.LayoutParams(0, -2, 1f))
            val picker = Spinner(activity).apply {
                id = View.generateViewId()
                adapter = ArrayAdapter(activity, android.R.layout.simple_spinner_dropdown_item, choices)
                setSelection(selection(key, choices, default))
            }
            label.labelFor = picker.id
            picker.onItemSelectedListener = object : AdapterView.OnItemSelectedListener {
                override fun onItemSelected(parent: AdapterView<*>, view: View?, position: Int, id: Long) {
                    if (position == selection(key, choices, default)) return
                    prefs.edit().putString("flutter.lumen_tv_sub_$key", choices[position]).apply()
                    update()
                }
                override fun onNothingSelected(parent: AdapterView<*>) = Unit
            }
            row.addView(picker, LinearLayout.LayoutParams(0, dp(48), 1.4f))
            content.addView(row)
        }
        addChoice("Text size", "size", sizes, "Medium")
        addChoice("Text color", "color", colors, "White")
        addChoice("Background", "box", boxes, "Clear")
        update()
        AlertDialog.Builder(activity)
            .setTitle("Subtitle appearance")
            .setView(ScrollView(activity).apply { addView(content) })
            .setPositiveButton("Done", null)
            .setOnDismissListener { onDismiss() }
            .show()
    }
}
