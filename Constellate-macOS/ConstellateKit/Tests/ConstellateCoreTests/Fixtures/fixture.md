---
title: "Debugging the borrow checker"
provider: grok
model: grok-3
created: 2025-06-15
---

**User:**

Why does the Rust borrow checker reject this iterator chain?

**Assistant:**

You are holding a mutable borrow across the `for` loop; collect first or restructure with indices.
