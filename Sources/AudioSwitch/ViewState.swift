import SwiftUI

/// SwiftUI's `State` property wrapper, referred to through a type alias.
///
/// Newer SDKs also declare a `@State` macro, and attribute lookup prefers the
/// macro; its implementation (SwiftUIMacros) ships only with Xcode, so a plain
/// Command Line Tools toolchain cannot build `@State`. Going through the alias
/// resolves to the property wrapper itself, which behaves identically and
/// builds with either toolchain.
typealias ViewState = SwiftUI.State
