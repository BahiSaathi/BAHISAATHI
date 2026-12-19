package com.bahisaathi.bahisaathi

import android.graphics.Canvas
import android.graphics.Paint
import android.graphics.Typeface
import android.graphics.pdf.PdfDocument
import android.text.Layout
import android.text.StaticLayout
import android.text.TextPaint
import java.io.ByteArrayOutputStream

/**
 * A report or bill as an A4 PDF (D-074), drawn with Android's own [PdfDocument] and
 * [StaticLayout], so a Hindi name is shaped exactly as on screen and no package is needed.
 *
 * Every figure arrives as finished text from Dart (integer paise already formatted):
 * nothing is computed here.
 */
class ReportPdf(report: Map<String, Any?>) {
    private class Column(val title: String, val weight: Int, val right: Boolean)

    private val title = report["title"] as? String ?: ""
    private val accent = (report["accent"] as? Number)?.toInt() ?: INK
    private val shop = strings(report["shop"])
    private val info = strings(report["info"])
    private val notes = strings(report["notes"])
    private val columns = (report["columns"] as? List<*>).orEmpty().map {
        val c = it as Map<*, *>
        Column(c["title"] as String, (c["weight"] as Number).toInt(), c["right"] == true)
    }
    private val rows = (report["rows"] as? List<*>).orEmpty().map { strings(it) }
    private val totals = (report["totals"] as? List<*>).orEmpty().map { strings(it) }

    private fun strings(v: Any?): List<String> = (v as? List<*>).orEmpty().map { it as? String ?: "" }

    fun render(): ByteArray {
        // Twice: the first pass only counts the pages, for "Page 1 / 3".
        val pages = Pass(0).run { draw(); finish(null) }
        val out = ByteArrayOutputStream()
        Pass(pages).run { draw(); finish(out) }
        return out.toByteArray()
    }

    private inner class Pass(private val totalPages: Int) {
        private val doc = PdfDocument()
        private var number = 0
        private var page: PdfDocument.Page? = null
        private var canvas = Canvas()
        private var y = MARGIN

        private fun paint(size: Float, color: Int = INK, bold: Boolean = false) =
            TextPaint(Paint.ANTI_ALIAS_FLAG).apply {
                textSize = size
                this.color = color
                typeface = if (bold) Typeface.DEFAULT_BOLD else Typeface.DEFAULT
            }

        private fun layout(text: String, p: TextPaint, width: Float, right: Boolean = false) =
            StaticLayout.Builder.obtain(text, 0, text.length, p, width.toInt().coerceAtLeast(1))
                .setAlignment(if (right) Layout.Alignment.ALIGN_OPPOSITE else Layout.Alignment.ALIGN_NORMAL)
                .build()

        private fun put(l: StaticLayout, x: Float, top: Float) {
            canvas.save()
            canvas.translate(x, top)
            l.draw(canvas)
            canvas.restore()
        }

        private fun rule(top: Float, color: Int) =
            canvas.drawLine(MARGIN, top, WIDTH - MARGIN, top, Paint().apply {
                this.color = color
                strokeWidth = 0.7f
            })

        private fun endPage() {
            val p = page ?: return
            put(layout("Page $number / $totalPages", paint(8f, MUTED), INNER, right = true), MARGIN, HEIGHT - MARGIN + 8f)
            doc.finishPage(p)
            page = null
        }

        private fun newPage() {
            endPage()
            number++
            val started = doc.startPage(PdfDocument.PageInfo.Builder(WIDTH.toInt(), HEIGHT.toInt(), number).create())
            page = started
            canvas = started.canvas
            y = MARGIN
        }

        /** Room for [height] more, on a new page if this one is full. True when it turned. */
        private fun room(height: Float): Boolean {
            if (y + height <= HEIGHT - MARGIN || y <= MARGIN) return false
            newPage()
            return true
        }

        private val widths: List<Float> = columns.sumOf { it.weight }.coerceAtLeast(1).let { sum ->
            columns.map { INNER * it.weight / sum }
        }

        private fun cells(texts: List<String>, p: TextPaint): Pair<List<StaticLayout>, Float> {
            val ls = columns.mapIndexed { i, c ->
                layout(texts.getOrElse(i) { "" }, p, widths[i] - 2 * PAD, c.right)
            }
            return ls to ((ls.maxOfOrNull { it.height } ?: 0) + 2 * PAD)
        }

        private fun drawCells(ls: List<StaticLayout>, height: Float) {
            var x = MARGIN
            ls.forEachIndexed { i, l ->
                put(l, x + PAD, y + PAD)
                x += widths[i]
            }
            y += height
        }

        private fun tableHead() {
            val (ls, h) = cells(columns.map { it.title }, paint(9f, WHITE, bold = true))
            canvas.drawRect(MARGIN, y, WIDTH - MARGIN, y + h, Paint().apply { color = accent })
            drawCells(ls, h)
        }

        fun draw() {
            newPage()
            // The shop on the left, the document's name and details on the right.
            val half = INNER / 2 - 8f
            var left = y
            shop.forEachIndexed { i, line ->
                val l = layout(line, if (i == 0) paint(15f, accent, bold = true) else paint(9f, MUTED), half)
                put(l, MARGIN, left)
                left += l.height + 2f
            }
            var right = y
            val rx = MARGIN + INNER / 2 + 8f
            val head = layout(title, paint(16f, INK, bold = true), half, right = true)
            put(head, rx, right)
            right += head.height + 3f
            for (line in info) {
                val l = layout(line, paint(9f), half, right = true)
                put(l, rx, right)
                right += l.height + 2f
            }
            y = maxOf(left, right) + 12f

            if (columns.isNotEmpty()) {
                tableHead()
                val body = paint(9.5f)
                for (row in rows) {
                    val (ls, h) = cells(row, body)
                    if (room(h)) tableHead()
                    drawCells(ls, h)
                    rule(y, LINE)
                }
                y += 10f
            }
            for (t in totals) {
                val strong = t.getOrNull(2) == "strong"
                val p = if (strong) paint(12f, accent, bold = true) else paint(10f)
                val label = layout(t.getOrElse(0) { "" }, p, INNER * 0.25f)
                val value = layout(t.getOrElse(1) { "" }, p, INNER * 0.3f, right = true)
                val h = maxOf(label.height, value.height) + 5f
                room(h)
                put(label, MARGIN + INNER * 0.45f, y)
                put(value, MARGIN + INNER * 0.7f, y)
                y += h
            }
            if (notes.isNotEmpty()) y += 10f
            for (n in notes) {
                val l = layout(n, paint(9f, MUTED), INNER)
                room(l.height + 4f)
                put(l, MARGIN, y)
                y += l.height + 4f
            }
            endPage()
        }

        fun finish(out: ByteArrayOutputStream?): Int {
            if (out != null) doc.writeTo(out)
            doc.close()
            return number
        }
    }

    private companion object {
        // A4 in points.
        const val WIDTH = 595f
        const val HEIGHT = 842f
        const val MARGIN = 36f
        const val INNER = WIDTH - 2 * MARGIN
        const val PAD = 4f
        const val WHITE = 0xFFFFFFFF.toInt()
        const val INK = 0xFF1E1E1E.toInt()
        const val MUTED = 0xFF666666.toInt()
        const val LINE = 0xFFDDDDDD.toInt()
    }
}
