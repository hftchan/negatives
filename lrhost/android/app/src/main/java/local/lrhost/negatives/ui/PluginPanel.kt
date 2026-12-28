package local.lrhost.negatives.ui

import android.graphics.BitmapFactory
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.*
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.alpha
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.PasswordVisualTransformation
import androidx.compose.ui.text.input.VisualTransformation
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import kotlinx.coroutines.launch
import local.lrhost.negatives.engine.SliderPreset
import local.lrhost.negatives.state.NegativesAppState
import local.lrhost.negatives.state.PlugNode
import local.lrhost.negatives.state.PlugWindow
import org.json.JSONArray

@Composable
fun PluginPanelView(w: PlugWindow, state: NegativesAppState, modifier: Modifier = Modifier) {
    val rev = w.rev
    val scope = rememberCoroutineScope()
    val tabs = w.outerTabs

    Column(modifier = modifier.background(FilmSurface)) {
        // Slider Presets bar when sliders are present
        val sliders = remember(rev) { w.visibleSliders() }
        if (sliders.isNotEmpty()) {
            SliderPresetsBar(w = w, state = state, sliders = sliders)
        }

        if (tabs != null && tabs.kids.isNotEmpty()) {
            val idx = (tabs.index - 1).coerceIn(0, tabs.kids.lastIndex)
            ScrollableTabRow(selectedTabIndex = idx, containerColor = FilmSurface, edgePadding = 8.dp) {
                tabs.kids.forEachIndexed { i, k ->
                    val label = when {
                        k.title.equals("wb", ignoreCase = true) -> "WB"
                        k.title.length > 3 && k.title == k.title.lowercase() -> k.title.replaceFirstChar { it.uppercase() }
                        else -> k.title
                    }
                    Tab(
                        selected = idx == i,
                        onClick = {
                            tabs.state = org.json.JSONObject(tabs.state.toString()).put("index", i + 1)
                            tabs.send(i + 1)
                        },
                        text = { Text(label, maxLines = 1) }
                    )
                }
            }
            Column(
                modifier = Modifier.weight(1f).verticalScroll(rememberScrollState()).padding(12.dp),
                verticalArrangement = Arrangement.spacedBy(8.dp)
            ) {
                PlugNodeView(tabs.kids[idx], scope)
            }
        } else {
            Column(
                modifier = Modifier.weight(1f).verticalScroll(rememberScrollState()).padding(12.dp),
                verticalArrangement = Arrangement.spacedBy(8.dp)
            ) {
                PlugNodeView(w.root, scope)
            }
        }

        HorizontalDivider(color = Color.White.copy(alpha = 0.12f))
        Row(
            modifier = Modifier.fillMaxWidth().padding(horizontal = 12.dp, vertical = 8.dp),
            horizontalArrangement = Arrangement.spacedBy(8.dp),
            verticalAlignment = Alignment.CenterVertically
        ) {
            if (w.cancel.isNotEmpty()) {
                OutlinedButton(onClick = { w.engine.closeWindow("cancel") }, enabled = !state.plugBusy) { Text(w.cancel) }
            }
            w.accessory?.let { acc -> Box(Modifier.weight(1f)) { PlugNodeView(acc, scope) } }
                ?: Spacer(Modifier.weight(1f))
            if (w.other.isNotEmpty()) {
                OutlinedButton(onClick = { w.engine.closeWindow("other") }, enabled = !state.plugBusy) { Text(w.other) }
            }
            Button(onClick = { w.engine.closeWindow("ok") }, enabled = !state.plugBusy) {
                Text(w.action, fontWeight = FontWeight.SemiBold)
            }
        }
    }
}

@Composable
fun PluginWindowDialog(w: PlugWindow, state: NegativesAppState) {
    val scope = rememberCoroutineScope()
    AlertDialog(
        onDismissRequest = { if (w.cancel.isNotEmpty()) w.engine.closeWindow("cancel") },
        title = { Text(w.title.ifEmpty { "Negative Lab Pro" }) },
        text = {
            Column(
                modifier = Modifier.heightIn(max = 460.dp).verticalScroll(rememberScrollState()),
                verticalArrangement = Arrangement.spacedBy(8.dp)
            ) {
                PlugNodeView(w.root, scope)
                w.accessory?.let { PlugNodeView(it, scope) }
            }
        },
        confirmButton = {
            Button(onClick = { w.engine.closeWindow("ok") }) { Text(w.action) }
        },
        dismissButton = {
            Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                if (w.other.isNotEmpty()) TextButton(onClick = { w.engine.closeWindow("other") }) { Text(w.other) }
                if (w.cancel.isNotEmpty()) TextButton(onClick = { w.engine.closeWindow("cancel") }) { Text(w.cancel) }
            }
        }
    )
}

@Composable
private fun SliderPresetsBar(w: PlugWindow, state: NegativesAppState, sliders: List<Pair<PlugNode, SliderPreset.Entry>>) {
    var expanded by remember { mutableStateOf(false) }
    var creating by remember { mutableStateOf(false) }
    var presetName by remember { mutableStateOf("") }
    val scope = rememberCoroutineScope()

    Row(
        modifier = Modifier.fillMaxWidth().padding(horizontal = 12.dp, vertical = 4.dp),
        horizontalArrangement = Arrangement.End,
        verticalAlignment = Alignment.CenterVertically
    ) {
        Box {
            TextButton(onClick = { expanded = true }) {
                Icon(Icons.Default.Tune, null, modifier = Modifier.size(16.dp))
                Spacer(Modifier.width(6.dp))
                Text("Slider Presets")
            }
            DropdownMenu(expanded = expanded, onDismissRequest = { expanded = false }) {
                DropdownMenuItem(
                    text = { Text("Save Current Sliders…") },
                    leadingIcon = { Icon(Icons.Default.AddCircleOutline, null) },
                    onClick = { expanded = false; presetName = ""; creating = true }
                )
                state.sliderPresets.filter { !it.isFilmStyle }.forEach { preset ->
                    DropdownMenuItem(
                        text = { Text(preset.name) },
                        leadingIcon = { Icon(Icons.Default.Tune, null) },
                        onClick = {
                            expanded = false
                            scope.launch {
                                var applied = 0
                                for (entry in preset.entries) {
                                    val match = w.visibleSliders().firstOrNull { entry.matches(it.second) }?.first ?: continue
                                    if (match.sliderValue != entry.value) {
                                        match.sliderValue = entry.value
                                        w.engine.setControlNow(match.id, entry.value)
                                    }
                                    applied++
                                }
                                w.engine.callLua("LR.sliding=0")
                                state.say("Applied $applied of ${preset.entries.size} sliders")
                            }
                        }
                    )
                }
            }
        }
    }

    if (creating) {
        AlertDialog(
            onDismissRequest = { creating = false },
            title = { Text("Save Slider Preset") },
            text = { OutlinedTextField(value = presetName, onValueChange = { presetName = it }, singleLine = true, label = { Text("Preset name") }) },
            confirmButton = {
                Button(
                    enabled = presetName.isNotBlank(),
                    onClick = {
                        val p = SliderPreset(name = presetName.trim().take(60), entries = sliders.map { it.second })
                        state.saveSliderPresets(state.sliderPresets + p)
                        creating = false
                    }
                ) { Text("Save") }
            },
            dismissButton = { TextButton(onClick = { creating = false }) { Text("Cancel") } }
        )
    }
}

@Composable
private fun PlugNodeView(n: PlugNode, scope: kotlinx.coroutines.CoroutineScope) {
    if (n.hidden) return
    val mod = Modifier.alpha(if (n.off) 0.45f else 1f)
    when (n.kind) {
        "column", "view", "scrolled_view", "tab_view_item", "placeholder" -> Column(
            modifier = mod.fillMaxWidth(), verticalArrangement = Arrangement.spacedBy(6.dp)
        ) { n.kids.forEach { PlugNodeView(it, scope) } }

        "group_box" -> Column(
            modifier = mod.fillMaxWidth()
                .background(Color.White.copy(alpha = 0.06f), RoundedCornerShape(12.dp))
                .padding(10.dp),
            verticalArrangement = Arrangement.spacedBy(6.dp)
        ) {
            if (n.title.isNotEmpty()) Text(n.title, style = MaterialTheme.typography.titleSmall, fontWeight = FontWeight.SemiBold)
            n.kids.forEach { PlugNodeView(it, scope) }
        }

        "tab_view" -> if (n.kids.isNotEmpty()) {
            val idx = (n.index - 1).coerceIn(0, n.kids.lastIndex)
            Column(modifier = mod.fillMaxWidth(), verticalArrangement = Arrangement.spacedBy(8.dp)) {
                ScrollableTabRow(selectedTabIndex = idx, containerColor = Color.Transparent, edgePadding = 0.dp) {
                    n.kids.forEachIndexed { i, k ->
                        Tab(selected = idx == i, onClick = { n.send(i + 1) }, text = { Text(k.title) })
                    }
                }
                PlugNodeView(n.kids[idx], scope)
            }
        }

        "row" -> PlugRowView(n, scope)
        "separator" -> HorizontalDivider(color = Color.White.copy(alpha = 0.14f), modifier = Modifier.padding(vertical = 2.dp))
        "spacer" -> Spacer(Modifier.height(2.dp))
        else -> PlugLeaf(n, wide = true, scope = scope)
    }
}

@Composable
private fun PlugRowView(n: PlugNode, scope: kotlinx.coroutines.CoroutineScope) {
    val leaves = remember(n.window.rev) {
        fun collect(node: PlugNode): List<PlugNode> =
            node.kids.filter { !it.hidden }.flatMap { if (it.kind in setOf("row", "column", "view")) collect(it) else listOf(it) }
        collect(n).filter { it.kind !in setOf("spacer", "separator") && !(it.kind == "static_text" && !it.tap && it.title.trim() in setOf("|", "/", "")) }
    }
    if (leaves.isEmpty()) return

    val hasComplex = n.kids.any { !it.hidden && it.kind in setOf("group_box", "tab_view", "scrolled_view") }
    if (hasComplex) {
        Column(verticalArrangement = Arrangement.spacedBy(8.dp)) { n.kids.forEach { PlugNodeView(it, scope) } }
        return
    }

    if (leaves.size > 2 && leaves.all { it.kind == "static_text" && it.tap }) {
        Row(
            modifier = Modifier.fillMaxWidth().horizontalScroll(rememberScrollState()),
            horizontalArrangement = Arrangement.spacedBy(8.dp)
        ) {
            leaves.forEach { x ->
                FilledTonalButton(onClick = { x.press() }, enabled = !x.off, contentPadding = PaddingValues(horizontal = 12.dp, vertical = 4.dp)) {
                    Text(x.title, style = MaterialTheme.typography.labelMedium)
                }
            }
        }
        return
    }

    val sliderIdx = leaves.indexOfFirst { it.kind == "slider" }
    if (sliderIdx >= 0) {
        val sNode = leaves[sliderIdx]
        val pic = if (sliderIdx > 0 && leaves[sliderIdx - 1].kind == "picture") leaves[sliderIdx - 1] else null
        val labels = leaves.subList(0, sliderIdx).filter { it.kind == "static_text" }
        val rest = leaves.subList(sliderIdx + 1, leaves.size)
        Row(
            modifier = Modifier.fillMaxWidth(),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(6.dp)
        ) {
            labels.forEach { l ->
                Box(Modifier.widthIn(min = 24.dp, max = 82.dp)) { PlugLeaf(l, wide = false, scope = scope) }
            }
            Box(Modifier.weight(1f)) { PlugSliderLeaf(sNode, pic, scope) }
            rest.forEach { r -> PlugLeaf(r, wide = false, scope = scope) }
        }
        return
    }

    Row(
        modifier = Modifier.fillMaxWidth(),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(8.dp)
    ) {
        if (leaves.size == 1) {
            PlugLeaf(leaves[0], wide = true, scope = scope)
        } else if (leaves.all { it.tap }) {
            leaves.forEach { x ->
                OutlinedButton(onClick = { x.press() }, enabled = !x.off, modifier = Modifier.weight(1f)) {
                    Text(x.title, maxLines = 1, overflow = TextOverflow.Ellipsis)
                }
            }
        } else {
            Box(Modifier.weight(1f)) { PlugLeaf(leaves[0], wide = false, scope = scope) }
            leaves.drop(1).forEach { x -> PlugLeaf(x, wide = false, scope = scope) }
        }
    }
}

@Composable
private fun PlugSliderLeaf(n: PlugNode, pic: PlugNode?, scope: kotlinx.coroutines.CoroutineScope) {
    val lo = n.minVal.toFloat(); val hi = n.maxVal.toFloat()
    val bm = remember(pic?.textValue) {
        pic?.textValue?.takeIf { it.isNotEmpty() }?.let { path ->
            n.window.engine.pluginImage(path)?.let { bytes -> BitmapFactory.decodeByteArray(bytes, 0, bytes.size) }
        }
    }
    Column {
        Slider(
            value = n.sliderValue.toFloat().coerceIn(lo, hi),
            onValueChange = { n.held = true; n.slide(it.toDouble(), scope) },
            onValueChangeFinished = { n.endSlide() },
            valueRange = lo..hi,
            enabled = !n.off
        )
        if (bm != null) {
            Image(
                bitmap = bm.asImageBitmap(),
                contentDescription = null,
                contentScale = ContentScale.FillBounds,
                modifier = Modifier.fillMaxWidth().height(3.dp).clip(CircleShape)
            )
        }
    }
}

@Composable
private fun PlugLeaf(n: PlugNode, wide: Boolean, scope: kotlinx.coroutines.CoroutineScope) {
    if (n.hidden) return
    when (n.kind) {
        "static_text" -> {
            if (n.title.length == 1 && "◀▶◄►‹›".contains(n.title)) {
                IconButton(onClick = { n.press() }, enabled = !n.off, modifier = Modifier.size(30.dp)) {
                    Icon(if ("◀◄‹".contains(n.title)) Icons.Default.ChevronLeft else Icons.Default.ChevronRight, null)
                }
            } else if (n.tap) {
                Text(
                    n.title,
                    fontWeight = if (n.bold) FontWeight.SemiBold else FontWeight.Normal,
                    color = FilmAmber,
                    style = MaterialTheme.typography.bodyMedium,
                    modifier = Modifier.clickable(enabled = !n.off) { n.press() }.padding(vertical = 4.dp)
                )
            } else {
                Text(
                    n.title,
                    fontWeight = if (n.bold) FontWeight.SemiBold else FontWeight.Normal,
                    style = if (n.title.length > 60) MaterialTheme.typography.bodySmall else MaterialTheme.typography.bodyMedium,
                    color = if (n.title.length > 60) MaterialTheme.colorScheme.onSurfaceVariant else MaterialTheme.colorScheme.onSurface
                )
            }
        }
        "push_button" -> Button(
            onClick = { n.press() },
            enabled = !n.off,
            modifier = if (wide) Modifier.fillMaxWidth() else Modifier
        ) { Text(n.title, fontWeight = FontWeight.SemiBold) }

        "checkbox" -> Row(verticalAlignment = Alignment.CenterVertically) {
            Checkbox(checked = n.on, onCheckedChange = { if (!n.off) n.send(it) }, enabled = !n.off)
            if (n.title.isNotEmpty()) Text(n.title, style = MaterialTheme.typography.bodyMedium)
        }

        "radio_button" -> Row(
            verticalAlignment = Alignment.CenterVertically,
            modifier = Modifier.clickable(enabled = !n.off) { n.send(true) }
        ) {
            RadioButton(selected = n.on, onClick = { n.send(true) }, enabled = !n.off)
            if (n.title.isNotEmpty()) Text(n.title, style = MaterialTheme.typography.bodyMedium)
        }

        "popup_menu", "combo_box", "simple_list" -> {
            var open by remember { mutableStateOf(false) }
            val itemsArr = n.state.optJSONArray("items") ?: JSONArray()
            val items = (0 until itemsArr.length()).map { itemsArr.optString(it, "") }
            val label = items.getOrNull(n.index - 1) ?: n.textValue.ifEmpty { "—" }
            Box {
                FilledTonalButton(onClick = { open = true }, enabled = !n.off, contentPadding = PaddingValues(horizontal = 12.dp, vertical = 4.dp)) {
                    Text(label, maxLines = 1, overflow = TextOverflow.Ellipsis)
                    Icon(Icons.Default.ArrowDropDown, null)
                }
                DropdownMenu(expanded = open, onDismissRequest = { open = false }) {
                    items.forEachIndexed { idx, item ->
                        if (item == "—") HorizontalDivider()
                        else DropdownMenuItem(
                            text = { Text(item, fontWeight = if (idx == n.index - 1) FontWeight.Bold else FontWeight.Normal) },
                            onClick = { open = false; n.send(idx + 1) }
                        )
                    }
                }
            }
        }

        "edit_field", "password_field" -> {
            var localText by remember(n.textValue) { mutableStateOf(n.textValue) }
            OutlinedTextField(
                value = localText,
                onValueChange = {
                    localText = it
                    if (n.immediate) n.send(it)
                },
                singleLine = true,
                enabled = !n.off,
                visualTransformation = if (n.kind == "password_field") PasswordVisualTransformation() else VisualTransformation.None,
                modifier = if (wide) Modifier.fillMaxWidth() else Modifier.widthIn(min = 64.dp, max = 140.dp)
            )
            LaunchedEffect(localText) {
                if (!n.immediate && localText != n.textValue) {
                    kotlinx.coroutines.delay(500)
                    n.send(localText)
                }
            }
        }

        "slider" -> PlugSliderLeaf(n, null, scope)
        "picture" -> {
            val bm = remember(n.textValue) {
                n.textValue.takeIf { it.isNotEmpty() }?.let { path ->
                    n.window.engine.pluginImage(path)?.let { bytes -> BitmapFactory.decodeByteArray(bytes, 0, bytes.size) }
                }
            }
            if (bm != null) Image(bitmap = bm.asImageBitmap(), contentDescription = null, modifier = Modifier.heightIn(max = 48.dp))
        }
    }
}
