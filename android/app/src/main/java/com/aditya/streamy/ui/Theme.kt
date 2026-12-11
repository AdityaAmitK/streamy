package com.aditya.streamy.ui

import androidx.compose.foundation.isSystemInDarkTheme
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.darkColorScheme
import androidx.compose.material3.lightColorScheme
import androidx.compose.runtime.Composable
import androidx.compose.ui.graphics.Color

private val StreamyDarkColors = darkColorScheme(
    primary = Color(0xFF6EA8FE),
    onPrimary = Color(0xFF061B38),
    primaryContainer = Color(0xFF1A3A6B),
    onPrimaryContainer = Color(0xFFD6E4FF),
    secondary = Color(0xFF9AA4B2),
    background = Color(0xFF0A0A0D),
    onBackground = Color(0xFFF3F4F6),
    surface = Color(0xFF121318),
    onSurface = Color(0xFFF3F4F6),
    surfaceVariant = Color(0xFF1C1E26),
    onSurfaceVariant = Color(0xFFA0A7B4),
    outline = Color(0xFF2B2E3A),
    error = Color(0xFFFF6B6B),
)

private val StreamyLightColors = lightColorScheme(
    primary = Color(0xFF1D62E6),
    onPrimary = Color.White,
    background = Color(0xFFF8F9FB),
    onBackground = Color(0xFF111318),
    surface = Color.White,
    onSurface = Color(0xFF111318),
    surfaceVariant = Color(0xFFECEFF4),
    onSurfaceVariant = Color(0xFF5A6270),
    outline = Color(0xFFD6DBE4),
)

@Composable
fun StreamyTheme(
    darkTheme: Boolean = isSystemInDarkTheme(),
    content: @Composable () -> Unit,
) {
    MaterialTheme(
        colorScheme = if (darkTheme) StreamyDarkColors else StreamyLightColors,
        content = content,
    )
}
