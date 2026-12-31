import SwiftUI

struct LibraryFilters: View {
  let selection: LibraryFilter
  let choose: (LibraryFilter) -> Void
  @Environment(\.colorScheme) private var scheme
  @Environment(\.layoutDirection) private var direction
  @State private var hovered: LibraryFilter?

  var body: some View {
    GeometryReader { area in
      let width = min(area.size.width, 366)
      let compact = width < 260
      let gap: CGFloat = compact ? 4 : 6
      let available = max(0, width - 4 * gap)
      let expanded = min(
        available, max(selection == .all || selection == .files ? 74 : 92, available * 0.38))
      HStack(spacing: gap) {
        ForEach(LibraryFilter.allCases, id: \.self) { filter in
          let selected = selection == filter
          tab(
            filter, selected: selected, width: selected ? expanded : (available - expanded) / 4,
            height: compact ? 26 : 30)
        }
      }
      .frame(maxHeight: .infinity)
    }
    .frame(maxWidth: 366, alignment: .leading)
    .frame(maxWidth: .infinity, alignment: .leading)
    .frame(height: 30)
    .focusable()
    .onKeyPress(keys: [.leftArrow, .rightArrow]) { press in
      let filters = LibraryFilter.allCases
      guard let index = filters.firstIndex(of: selection) else { return .ignored }
      let forward = (press.key == .rightArrow) == (direction == .leftToRight)
      select(filters[(index + (forward ? 1 : -1) + filters.count) % filters.count])
      return .handled
    }
    .accessibilityElement(children: .contain)
    .accessibilityLabel("Library filters")
    .accessibilityValue(selection.title)
    .transaction { transaction in
      transaction.animation = nil
      transaction.disablesAnimations = true
    }
  }

  private func select(_ filter: LibraryFilter) {
    var transaction = Transaction(animation: nil)
    transaction.disablesAnimations = true
    withTransaction(transaction) {
      choose(filter)
    }
  }

  private func tab(_ filter: LibraryFilter, selected: Bool, width: CGFloat, height: CGFloat)
    -> some View
  {
    let ink = scheme == .dark ? Color.voxInkDark : Color.voxInk
    let contrast = scheme == .dark ? Color.voxInkOnLight : Color.white
    return Button {
      select(filter)
    } label: {
      HStack(spacing: 5) {
        Image(systemName: filter.symbol)
          .frame(width: 14)
        if selected {
          Text(filter == .attention ? "Attention" : filter.title)
            .lineLimit(1)
            .fixedSize(horizontal: true, vertical: false)
        }
      }
      .font(.system(size: 12, weight: .semibold))
      .foregroundStyle(selected ? contrast : ink.opacity(0.65))
      .frame(width: width, height: height)
      .contentShape(Capsule())
    }
    .buttonStyle(FilterButtonStyle(ink: ink, selected: selected, hovered: hovered == filter))
    .focusable(false)
    .onHover { inside in
      if inside { hovered = filter } else if hovered == filter { hovered = nil }
    }
    .help(filter.title)
    .accessibilityLabel(filter.title)
    .accessibilityAddTraits(selected ? .isSelected : [])
  }
}

private struct FilterButtonStyle: ButtonStyle {
  let ink: Color
  let selected: Bool
  let hovered: Bool

  func makeBody(configuration: Configuration) -> some View {
    configuration.label
      .background(
        ink.opacity(
          selected
            ? (configuration.isPressed ? 0.78 : hovered ? 0.88 : 1)
            : (configuration.isPressed ? 0.2 : hovered ? 0.14 : 0.065)),
        in: Capsule()
      )
  }
}
