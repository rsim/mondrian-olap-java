/*
* This software is subject to the terms of the Eclipse Public License v1.0
* Agreement, available at the following URL:
* http://www.eclipse.org/legal/epl-v10.html.
* You must accept the terms of that agreement to use this software.
*
* Copyright (c) 2002-2017 Hitachi Vantara..  All rights reserved.
*/

package mondrian.olap.fun;

import mondrian.calc.*;
import mondrian.calc.impl.GenericCalc;
import mondrian.calc.impl.GenericIterCalc;
import mondrian.mdx.MdxVisitorImpl;
import mondrian.mdx.MemberExpr;
import mondrian.mdx.NamedSetExpr;
import mondrian.mdx.ParameterExpr;
import mondrian.mdx.ResolvedFunCall;
import mondrian.olap.*;
import mondrian.olap.type.SetType;
import mondrian.olap.type.Type;

import java.io.PrintWriter;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.Collections;
import java.util.IdentityHashMap;
import java.util.List;
import java.util.Set;

/**
 * Definition of the <code>Cache</code> system function, which is smart enough
 * to evaluate its argument only once.
 *
 * @author jhyde
 * @since 2005/8/14
 */
public class CacheFunDef extends FunDefBase {
    static final String NAME = "Cache";
    private static final String SIGNATURE = "Cache(<<Exp>>)";
    private static final String DESCRIPTION =
        "Evaluates and returns its sole argument, applying statement-level caching";
    private static final Syntax SYNTAX = Syntax.Function;
    static final CacheFunResolver Resolver = new CacheFunResolver();

    CacheFunDef(
        String name,
        String signature,
        String description,
        Syntax syntax,
        int category,
        Type type)
    {
        super(
            name, signature, description, syntax,
            category, new int[] {category});
        Util.discard(type);
    }

    public void unparse(Exp[] args, PrintWriter pw) {
        args[0].unparse(pw);
    }

    public Calc compileCall(ResolvedFunCall call, ExpCompiler compiler) {
        final Exp exp = call.getArg(0);
        // PATCH: A function such as Filter removes the hierarchies of its set
        // from the dependencies of its condition, also the dependency on all
        // hierarchies which stands for the position of a named set. Then the
        // cache key has no member which differs between the positions. A set
        // is compiled as a list, as the cached result is a list, so that an
        // aggregate such as Sum reads it as a list and processes the
        // unrelated dimensions of a virtual cube.
        if (usesNamedSetPosition(exp)) {
            return call.getType() instanceof SetType
                ? compiler.compileList(exp)
                : compiler.compile(exp);
        }
        // PATCH: Identical expressions share the cached list, so a caller
        // which reads it as a list gets a copy. A function such as Tail
        // returns its input list unchanged, and Hierarchize then sorts that
        // list in place. A caller which iterates the set with
        // evaluateIterable, such as Count, gets the cached list itself. Sum, Avg and Aggregate read the set as a
        // list, so they get a copy, which costs less than the evaluation of
        // their value for each tuple. The list of a named set sets
        // the position of the named set while the caller iterates it, and a
        // copy would not. An expression which names a named set, such as
        // {[S]} or Tail([S]), can return that list, so its result is not
        // copied, and it keeps its own cache entry, as before the shared keys.
        final boolean set = call.getType() instanceof SetType;
        final boolean copy = set && !namesNamedSet(exp);
        // PATCH: Identical expressions share the results, see cacheKey. A
        // shared set is cached as a list: a caller such as Count would
        // otherwise cache a lazy iterable, which a caller such as Sum
        // evaluates again for each use.
        final ExpCacheDescriptor cacheDescriptor = copy
            ? new ExpCacheDescriptor(
                exp, compiler.compileList(exp), compiler.getEvaluator(),
                cacheKey(exp, compiler))
            : new ExpCacheDescriptor(
                exp, compiler, set ? exp : cacheKey(exp, compiler));
        if (set) {
            return new GenericIterCalc(call) {
                // PATCH: A caller which reads the set with evaluate, such as
                // IIf, can pass the list to Tail and then to Hierarchize, so
                // it gets a copy too.
                public Object evaluate(Evaluator evaluator) {
                    final Object result =
                        evaluator.getCachedResult(cacheDescriptor);
                    return copy && result instanceof TupleList
                        ? ((TupleList) result).cloneList(-1)
                        : result;
                }

                public TupleIterable evaluateIterable(Evaluator evaluator) {
                    return (TupleIterable)
                        evaluator.getCachedResult(cacheDescriptor);
                }

                public TupleList evaluateList(Evaluator evaluator) {
                    final Object result = evaluate(evaluator);
                    if (result instanceof TupleList) {
                        return (TupleList) result;
                    }
                    return TupleCollections.materialize(
                        (TupleIterable) result, true);
                }

                public Calc[] getCalcs() {
                    return new Calc[] {cacheDescriptor.getCalc()};
                }

                public ResultStyle getResultStyle() {
                    // cached lists are immutable
                    return ResultStyle.LIST;
                }
            };
        } else {
            return new GenericCalc(call) {
                public Object evaluate(Evaluator evaluator) {
                    return evaluator.getCachedResult(cacheDescriptor);
                }

                public Calc[] getCalcs() {
                    return new Calc[] {cacheDescriptor.getCalc()};
                }

                public ResultStyle getResultStyle() {
                    return ResultStyle.VALUE;
                }
            };
        }
    }

    // PATCH: Identical expressions of one cube share the cached results, for
    // example the set of Sum(Filter(...)) / Count(Filter(...)). The MDX text
    // and the members and named sets which it names identify an expression,
    // unless it uses the position of a named set or a set alias, see
    // usesNamedSetPositionOrSetAlias. The text alone does not identify the
    // members: a query calculated member can redefine a cube calculated
    // member with the same name, and members with the same name under one
    // parent, which a key such as &[123] names, have the same unique name.
    static Object cacheKey(Exp exp, ExpCompiler compiler) {
        final NamedSetStateFinder finder = new NamedSetStateFinder(exp, true);
        if (finder.found) {
            return exp;
        }
        return Arrays.asList(
            compiler.getEvaluator().getCube(),
            Util.unparse(exp),
            new IdentityKey(finder.namedObjects.toArray()));
    }

    /**
     * Returns whether the expression uses the CurrentOrdinal or the Current
     * tuple of a named set. The iteration of a named set sets the current
     * members to its current tuple, which a cache key has, but not its
     * position. Such an expression can have another value in each position,
     * also when a tuple overrides the current members.
     */
    // PATCH: A new method of the Cache() key.
    public static boolean usesNamedSetPosition(Exp exp) {
        return new NamedSetStateFinder(exp, false).found;
    }

    /**
     * Returns whether one of the expressions uses the position of a named
     * set, see usesNamedSetPosition(Exp).
     */
    // PATCH: A new method of the Cache() key.
    public static boolean usesNamedSetPosition(List<Exp> exps) {
        return new NamedSetStateFinder(exps, false).found;
    }

    /**
     * Returns whether the expression uses the position of a named set, see
     * usesNamedSetPosition, or a set alias. The MDX text names a set alias
     * ({...} AS name) by its name, and two formulas can define an alias with
     * the same name for other sets.
     */
    // PATCH: A new method of the Cache() key.
    public static boolean usesNamedSetPositionOrSetAlias(Exp exp) {
        return new NamedSetStateFinder(exp, true).found;
    }

    // PATCH: A new method of the Cache() copy.
    // A set parameter can return the list of a named set, for example its
    // default value.
    private static boolean namesNamedSet(Exp exp) {
        for (Object namedObject : new NamedSetStateFinder(exp, false).namedObjects) {
            if (namedObject instanceof NamedSet
                || namedObject instanceof Parameter
                && ((Parameter) namedObject).getType() instanceof SetType)
            {
                return true;
            }
        }
        return false;
    }

    // The finder follows the formulas of the calculated members, the
    // definitions of the named sets and the default values of the parameters
    // which the expression names, each once.
    // It does not find a calculated member which the expression reaches only
    // through the current member of a hierarchy or through StrToMember.
    // It collects the members and named sets which the expression
    // itself names, not those of the formulas and definitions which it
    // follows.
    // PATCH: A new class of the Cache() key.
    private static class NamedSetStateFinder extends MdxVisitorImpl {
        private final boolean includeSetAliases;
        // Members with the same unique name are equal, for example a query
        // calculated member which redefines a cube calculated member.
        private final Set<Object> followedObjects =
            Collections.newSetFromMap(new IdentityHashMap<Object, Boolean>());
        private final List<Object> namedObjects = new ArrayList<Object>();
        private int followDepth;
        private boolean found;

        NamedSetStateFinder(Exp exp, boolean includeSetAliases) {
            this.includeSetAliases = includeSetAliases;
            exp.accept(this);
        }

        // One finder for several expressions follows each named formula
        // once.
        NamedSetStateFinder(List<Exp> exps, boolean includeSetAliases) {
            this.includeSetAliases = includeSetAliases;
            for (Exp exp : exps) {
                if (found) {
                    break;
                }
                exp.accept(this);
            }
        }

        public Object visit(ResolvedFunCall call) {
            final FunDef funDef = call.getFunDef();
            if (funDef instanceof NamedSetCurrentOrdinalFunDef
                || funDef instanceof NamedSetCurrentFunDef)
            {
                found = true;
            }
            if (found) {
                turnOffVisitChildren();
            }
            return null;
        }

        public Object visit(NamedSetExpr namedSetExpr) {
            final NamedSet namedSet = namedSetExpr.getNamedSet();
            if (includeSetAliases
                && namedSet instanceof Query.ScopedNamedSet)
            {
                found = true;
            }
            if (followDepth == 0) {
                namedObjects.add(namedSet);
            }
            follow(namedSet, namedSet.getExp());
            // NamedSetExpr visits the definition of its named set unless this
            // method turns it off. The finder follows the definition itself.
            // The visits in follow reset the flag, so it is turned off after
            // them.
            turnOffVisitChildren();
            return null;
        }

        public Object visit(MemberExpr memberExpr) {
            final Member member = memberExpr.getMember();
            if (followDepth == 0) {
                namedObjects.add(member);
            }
            if (member.isCalculated()) {
                follow(member, member.getExpression());
            }
            return null;
        }

        // ParameterExpr does not visit the default value of its parameter.
        public Object visit(ParameterExpr parameterExpr) {
            final Parameter parameter = parameterExpr.getParameter();
            if (followDepth == 0) {
                namedObjects.add(parameter);
            }
            follow(parameter, parameter.getDefaultExp());
            return null;
        }

        private void follow(Object namedObject, Exp definition) {
            if (found || definition == null
                || !followedObjects.add(namedObject))
            {
                return;
            }
            followDepth++;
            try {
                definition.accept(this);
            } finally {
                followDepth--;
            }
        }
    }

    // A list of objects which are equal only to the same objects. Two members
    // or named sets with the same unique name are equal by name.
    // PATCH: A new class of the Cache() key.
    private static final class IdentityKey {
        private final Object[] objects;
        private final int hash;

        IdentityKey(Object[] objects) {
            this.objects = objects;
            int hash = 1;
            for (Object object : objects) {
                hash = 31 * hash + System.identityHashCode(object);
            }
            this.hash = hash;
        }

        public int hashCode() {
            return hash;
        }

        public boolean equals(Object other) {
            if (!(other instanceof IdentityKey)) {
                return false;
            }
            final Object[] otherObjects = ((IdentityKey) other).objects;
            if (otherObjects.length != objects.length) {
                return false;
            }
            for (int i = 0; i < objects.length; i++) {
                if (objects[i] != otherObjects[i]) {
                    return false;
                }
            }
            return true;
        }
    }

    public static class CacheFunResolver extends ResolverBase {
        CacheFunResolver() {
            super(NAME, SIGNATURE, DESCRIPTION, SYNTAX);
        }

        public FunDef resolve(
            Exp[] args,
            Validator validator,
            List<Conversion> conversions)
        {
            if (args.length != 1) {
                return null;
            }
            final Exp exp = args[0];
            final int category = exp.getCategory();
            final Type type = exp.getType();
            return new CacheFunDef(
                NAME, SIGNATURE, DESCRIPTION, SYNTAX,
                category, type);
        }

        public boolean requiresExpression(int k) {
            return false;
        }
    }
}

// End CacheFunDef.java
