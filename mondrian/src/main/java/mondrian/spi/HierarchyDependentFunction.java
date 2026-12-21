/*
// This software is subject to the terms of the Eclipse Public License v1.0
// Agreement, available at the following URL:
// http://www.eclipse.org/legal/epl-v10.html.
// You must accept the terms of that agreement to use this software.
//
// Copyright (C) 2026 eazyBI
// All Rights Reserved.
*/

package mondrian.spi;

import mondrian.olap.Exp;
import mondrian.olap.Hierarchy;

/**
 * Optional interface of a {@link UserDefinedFunction} which declares the
 * hierarchies whose current member it reads from the evaluator.
 *
 * <p>Mondrian assumes that a user-defined function which does not implement
 * this interface depends on all hierarchies. This disables the expression
 * cache for all expressions which call the function.
 *
 * <p>The result of a function call also depends on the hierarchies which its
 * argument expressions depend on, so {@link #dependsOn} does not need to
 * check the arguments. Implement this interface only when the result of the
 * function is determined by its arguments and by the current members of the
 * hierarchies for which {@link #dependsOn} returns true. For example, do not
 * implement it in a function which evaluates its arguments in another
 * context, or which evaluates cells in the current context. The
 * {@link UserDefinedFunction.Argument#evaluateScalar} method of a member or
 * tuple argument evaluates a cell, and the dependencies of the argument do
 * not include the hierarchies of that cell.
 *
 * @since Dec 2026
 */
public interface HierarchyDependentFunction {
    /**
     * Returns whether the function reads the current member of a hierarchy
     * from the evaluator.
     *
     * @param hierarchy Hierarchy
     * @param arguments Argument expressions of the function call
     * @return Whether the function result depends on the current member of
     *   the hierarchy
     */
    boolean dependsOn(Hierarchy hierarchy, Exp[] arguments);
}

// End HierarchyDependentFunction.java
