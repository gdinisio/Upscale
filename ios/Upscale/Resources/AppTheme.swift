//
//  AppTheme.swift
//  Upscale
//
//  Created by Giovanni Di Nisio on 18/12/2025.
//

import SwiftUI

enum Theme {
    static let accent = Color.accentColor
    #if canImport(UIKit)
    static let background = Color(.systemBackground)
    #else
    static let background = Color(.windowBackgroundColor)
    #endif
    static let title = Color.primary
    static let caption = Color.secondary
    static let secondary = Color.secondary
}
