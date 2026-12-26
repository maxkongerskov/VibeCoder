//
//  ArtifactCardView.swift
//  Minimal inline style (Claude Desktop aesthetic)
//

import SwiftUI

struct ArtifactCardView: View {
    let card: ArtifactCard
    var isSelected: Bool
    let onSelect: () -> Void

    @State private var expanded: Bool = true
    @State private var appeared = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // Inline header row
            Button(action: onSelect) {
                HStack(spacing: 8) {
                    statusIcon
                    Text(card.title)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(Theme.Palette.primary)
                        .lineLimit(1)
                    if let sub = card.subtitle {
                        Text("·")
                            .foregroundStyle(Theme.Palette.tertiary)
                        Text(sub)
                            .font(.system(size: 11))
                            .foregroundStyle(Theme.Palette.secondary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 0)
                    Button {
                        withAnimation(.easeInOut(duration: 0.15)) { expanded.toggle() }
                    } label: {
                        Image(systemName: expanded ? "chevron.up" : "chevron.down")
                            .font(.system(size: 10))
                            .foregroundStyle(Theme.Palette.tertiary)
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if expanded {
                cardBody
                    .padding(.horizontal, 10)
                    .padding(.bottom, 8)
            }
        }
        .opacity(appeared ? 1 : 0)
        .onAppear {
            withAnimation(.easeOut(duration: 0.2)) { appeared = true }
        }
    }

    @ViewBuilder
    private var cardBody: some View {
        switch card.kind {
        case .filePreview(let path):
            ArtifactFilePreviewView(content: card.body, path: path)
        case .diff(let path):
            ArtifactDiffView(diffText: card.body, maxHeight: 320, languageHint: path)
        case .terminal:
            ArtifactDiffView(diffText: card.body, maxHeight: 280)
        case .searchResults, .webResult, .toolOutput:
            ScrollView {
                Text(card.body.isEmpty ? card.input : card.body)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(Theme.Palette.secondary)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: 280)
        }
    }

    @ViewBuilder
    private var statusIcon: some View {
        switch card.status {
        case .pending:
            Circle()
                .stroke(Theme.Palette.tertiary, lineWidth: 1.5)
                .frame(width: 10, height: 10)
        case .running:
            ProgressView().scaleEffect(0.55).frame(width: 14, height: 14)
        case .success:
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 12))
                .foregroundStyle(Theme.Palette.success)
        case .failure:
            Image(systemName: "xmark.circle.fill")
                .font(.system(size: 12))
                .foregroundStyle(Theme.Palette.error)
        }
    }
}