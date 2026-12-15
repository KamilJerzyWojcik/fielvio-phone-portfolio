import Foundation
import SwiftParser
import SwiftSyntax

/// Parse syntax, not comments/regex matches, and enforce the presentation boundary.
/// Typed keys plus bundle/UI tests cover semantics that syntax cannot establish.
final class LocalizationVisitor: SyntaxVisitor {
    let path: String
    let converter: SourceLocationConverter
    let isUI: Bool
    var diagnostics: [[String: Any]] = []
    private let brands: Set<String> = ["FielvioPhone"]

    init(path: String, tree: SourceFileSyntax) {
        self.path = path
        converter = SourceLocationConverter(fileName: path, tree: tree)
        isUI = path.contains("/Sources/UI/")
        super.init(viewMode: .sourceAccurate)
    }
    private func reject(_ node: some SyntaxProtocol, _ message: String) {
        diagnostics.append(["path": path, "line": converter.location(for: node.positionAfterSkippingLeadingTrivia).line, "message": message])
    }
    private func name(_ expression: ExprSyntax) -> String {
        if let member = expression.as(MemberAccessExprSyntax.self) { return member.declName.baseName.text }
        return expression.as(DeclReferenceExprSyntax.self)?.baseName.text ?? ""
    }
    private func literal(_ expression: ExprSyntax) -> String? {
        guard let value = expression.as(StringLiteralExprSyntax.self) else { return nil }
        return value.segments.compactMap { $0.as(StringSegmentSyntax.self)?.content.text }.joined()
    }
    private func typeName(_ type: TypeSyntax) -> String {
        if let value = type.as(IdentifierTypeSyntax.self) { return value.name.text }
        if let value = type.as(MemberTypeSyntax.self) { return value.name.text }
        if let value = type.as(AttributedTypeSyntax.self) { return typeName(value.baseType) }
        if let value = type.as(SomeOrAnyTypeSyntax.self) { return typeName(value.constraint) }
        return ""
    }
    private func presentationContext(_ node: some SyntaxProtocol) -> Bool {
        if isUI { return true }
        let types: Set<String> = ["View", "App", "Scene", "ViewModifier", "UIViewRepresentable",
                                  "UIViewControllerRepresentable", "UIView", "UIViewController"]
        var ancestor: Syntax? = Syntax(node)
        while let scope = ancestor {
            let inheritance = scope.as(StructDeclSyntax.self)?.inheritanceClause
                ?? scope.as(ClassDeclSyntax.self)?.inheritanceClause
                ?? scope.as(EnumDeclSyntax.self)?.inheritanceClause
                ?? scope.as(ExtensionDeclSyntax.self)?.inheritanceClause
            if let inheritance, inheritance.inheritedTypes.contains(where: { types.contains(typeName($0.type)) }) {
                return true
            }
            // A computed view or view-building helper is presentation even if
            // the enclosing model/extension itself does not conform to View.
            if let type = scope.as(FunctionDeclSyntax.self)?.signature.returnClause?.type,
               types.contains(typeName(type)) { return true }
            if let type = scope.as(PatternBindingSyntax.self)?.typeAnnotation?.type,
               types.contains(typeName(type)) { return true }
            ancestor = scope.parent
        }
        return false
    }
    override func visit(_ node: FunctionCallExprSyntax) -> SyntaxVisitorContinueKind {
        let function = name(node.calledExpression)
        let labels = Set(node.arguments.compactMap { $0.label?.text })
        if ["LocalizedStringKey", "NSLocalizedString", "localizedString"].contains(function)
            || (function == "String" && (!labels.isDisjoint(with: ["localized", "format"]))) {
            reject(node, "Use the typed MobileLocalization owner for lookup and formatting")
        }
        guard presentationContext(node) else { return .visitChildren }
        if function == "formatted" {
            reject(node, "Use MobileLocalization formatting with the explicit UI locale")
        }
        if function == "Text", let first = node.arguments.first {
            if first.label?.text != "verbatim" {
                reject(node, "Use MobileText for catalog copy; Text(verbatim:) is only for resolved text or data")
            } else if let text = literal(first.expression), text.contains(where: { $0.isLetter }), !brands.contains(text) {
                reject(node, "Literal UI copy belongs in Localizable.xcstrings, including verbatim Text")
            }
        }
        if ["Button", "Label", "Link", "Toggle", "Picker", "Section", "GroupBox"].contains(function),
           let first = node.arguments.first, first.label == nil {
            reject(node, "Use a localized label closure instead of a String title")
        }
        if ["navigationTitle", "accessibilityLabel", "accessibilityHint", "accessibilityValue", "alert", "confirmationDialog"].contains(function),
           let first = node.arguments.first, literal(first.expression) != nil {
            reject(node, "Use the typed localization presentation API for user-facing labels")
        }
        return .visitChildren
    }
    override func visit(_ node: StringLiteralExprSyntax) -> SyntaxVisitorContinueKind {
        guard presentationContext(node) else { return .visitChildren }
        let text = node.segments.compactMap { $0.as(StringSegmentSyntax.self)?.content.text }.joined()
        // This also catches copy hidden in a local variable before Text(verbatim:).
        if text.hasPrefix("mobile.") || (text.contains(where: { $0.isLetter }) && text.contains(where: { $0.isWhitespace }) && !brands.contains(text)) {
            reject(node, "Keep UI copy in the catalog and reference a generated MobileStringKey")
        }
        return .visitChildren
    }
    override func visit(_ node: PatternBindingSyntax) -> SyntaxVisitorContinueKind {
        if presentationContext(node), let expression = node.initializer?.value, let text = literal(expression),
           text.contains(where: { $0.isLetter }), !brands.contains(text) {
            reject(node, "A literal UI String property bypasses typed copy; use MobileStringKey or explicit data")
        }
        return .visitChildren
    }
}

var allDiagnostics: [[String: Any]] = []
for path in CommandLine.arguments.dropFirst() {
    let source = try String(contentsOfFile: path, encoding: .utf8)
    let tree = Parser.parse(source: source)
    let visitor = LocalizationVisitor(path: path, tree: tree)
    visitor.walk(tree)
    allDiagnostics += visitor.diagnostics
}
let output = try JSONSerialization.data(withJSONObject: allDiagnostics, options: [.sortedKeys])
print(String(decoding: output, as: UTF8.self))
