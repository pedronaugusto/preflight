//! The compiled glint rules of a project that gives `Config.lint_rules` none: the lint runs
//! glint's rules and those the packages declare. A project's own module takes this one's place,
//! with preflight's glint as its `glint` import, and declares its rules the same way.
const glint = @import("glint");

pub const rules: []const glint.ProjectRule = &.{};
