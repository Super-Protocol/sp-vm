#!/usr/bin/env python3
"""Just enough of the ARM template language to evaluate what a template renders.

Why this exists: the one-click Azure template writes each node's
`/sp/swarm/config.yaml` itself (scripts/azure/template/nodes.bicep), and a
mistake in that YAML is a cluster that forms wrong — a node that lists itself in
its own gossip peers forms a swarm of one, and the PKI chain assembles over the
top of it as if nothing were wrong (SUP-988). Nothing about that is visible from
the template's text, and finding it on a real deployment costs an Azure bring-up
per attempt.

So test_azure_template.py evaluates the committed mainTemplate.json offline and
asserts on the documents that come out. That needs an evaluator for the handful
of ARM functions the template actually uses, which is what this is. It is NOT a
general ARM implementation: an unsupported function raises, so a template that
grows a new one makes the test say so rather than quietly stop checking.
"""

import base64
import json
import re

__all__ = ["evaluate", "ArmError"]


class ArmError(Exception):
    """An expression this evaluator does not implement, or cannot evaluate."""


# --------------------------------------------------------------------------
# Tokenizer and parser for `[ <expression> ]`
# --------------------------------------------------------------------------

_TOKEN = re.compile(
    r"""
    (?P<space>\s+)
  | (?P<string>'(?:[^']|'')*')
  | (?P<number>-?\d+)
  | (?P<name>[A-Za-z_][A-Za-z0-9_]*)
  | (?P<punct>[(),\[\].])
    """,
    re.VERBOSE | re.DOTALL,
)


def _tokenize(text):
    tokens = []
    position = 0
    while position < len(text):
        match = _TOKEN.match(text, position)
        if match is None:
            raise ArmError(f"cannot tokenize at offset {position}: {text[position:position + 40]!r}")
        position = match.end()
        kind = match.lastgroup
        if kind == "space":
            continue
        value = match.group()
        if kind == "string":
            # ARM escapes a single quote by doubling it.
            value = value[1:-1].replace("''", "'")
        elif kind == "number":
            value = int(value)
        tokens.append((kind, value))
    return tokens


class _Parser:
    def __init__(self, tokens):
        self.tokens = tokens
        self.index = 0

    def peek(self):
        return self.tokens[self.index] if self.index < len(self.tokens) else (None, None)

    def take(self, kind=None, value=None):
        if self.index >= len(self.tokens):
            raise ArmError("expression ended early")
        token = self.tokens[self.index]
        if kind is not None and token[0] != kind:
            raise ArmError(f"expected {kind}, got {token!r}")
        if value is not None and token[1] != value:
            raise ArmError(f"expected {value!r}, got {token!r}")
        self.index += 1
        return token

    def parse(self):
        node = self.expression()
        if self.index != len(self.tokens):
            raise ArmError(f"trailing tokens: {self.tokens[self.index:]!r}")
        return node

    def expression(self):
        node = self.primary()
        # Postfix indexing and member access: parameters('x')[0], o.value
        while True:
            kind, value = self.peek()
            if kind == "punct" and value == "[":
                self.take("punct", "[")
                index = self.expression()
                self.take("punct", "]")
                node = ("index", node, index)
            elif kind == "punct" and value == ".":
                self.take("punct", ".")
                _, member = self.take("name")
                node = ("member", node, member)
            else:
                return node

    def primary(self):
        kind, value = self.peek()
        if kind == "string":
            self.take()
            return ("literal", value)
        if kind == "number":
            self.take()
            return ("literal", value)
        if kind == "name":
            self.take()
            self.take("punct", "(")
            arguments = []
            if self.peek() != ("punct", ")"):
                arguments.append(self.expression())
                while self.peek() == ("punct", ","):
                    self.take("punct", ",")
                    arguments.append(self.expression())
            self.take("punct", ")")
            return ("call", value, arguments)
        raise ArmError(f"unexpected token {self.tokens[self.index:self.index + 1]!r}")


# --------------------------------------------------------------------------
# Evaluator
# --------------------------------------------------------------------------

# Functions whose arguments must NOT be evaluated before the function runs.
_LAZY = {"lambda", "map", "filter", "reduce", "sort", "if"}


class _Context:
    def __init__(self, parameters, variables, copy_index, lambda_scope=None):
        self.parameters = parameters
        self.variables = variables
        self.copy_index = copy_index
        self.lambda_scope = lambda_scope or {}

    def with_lambda(self, name, value):
        scope = dict(self.lambda_scope)
        scope[name] = value
        return _Context(self.parameters, self.variables, self.copy_index, scope)


def _format(template, arguments):
    def substitute(match):
        return str(arguments[int(match.group(1))])

    return re.sub(r"\{(\d+)\}", substitute, template)


def _evaluate_node(node, context):
    kind = node[0]
    if kind == "literal":
        return node[1]
    if kind == "index":
        target = _evaluate_node(node[1], context)
        index = _evaluate_node(node[2], context)
        return target[index]
    if kind == "member":
        target = _evaluate_node(node[1], context)
        return target[node[2]]
    if kind != "call":
        raise ArmError(f"unknown node {kind}")

    name, arguments = node[1], node[2]
    lowered = name.lower()

    if lowered == "parameters":
        key = _evaluate_node(arguments[0], context)
        if key not in context.parameters:
            raise ArmError(f"no such parameter: {key}")
        return context.parameters[key]
    if lowered == "variables":
        key = _evaluate_node(arguments[0], context)
        if key not in context.variables:
            raise ArmError(f"no such variable: {key}")
        return context.variables[key]
    if lowered == "lambdavariables":
        key = _evaluate_node(arguments[0], context)
        if key not in context.lambda_scope:
            raise ArmError(f"lambda variable {key} is not in scope")
        return context.lambda_scope[key]
    if lowered == "copyindex":
        key = _evaluate_node(arguments[0], context) if arguments else None
        if isinstance(context.copy_index, dict):
            if key is None:
                raise ArmError("copyIndex() without a name needs a single copy index")
            return context.copy_index[key]
        return context.copy_index
    if lowered == "if":
        condition = _evaluate_node(arguments[0], context)
        return _evaluate_node(arguments[1] if condition else arguments[2], context)
    if lowered == "map":
        items = _evaluate_node(arguments[0], context)
        body = arguments[1]
        if body[0] != "call" or body[1].lower() != "lambda":
            raise ArmError("map() expects a lambda")
        variable = _evaluate_node(body[2][0], context)
        return [_evaluate_node(body[2][1], context.with_lambda(variable, item)) for item in items]

    if lowered in _LAZY:
        raise ArmError(f"{name}() is not implemented")

    values = [_evaluate_node(argument, context) for argument in arguments]

    if lowered == "createarray":
        return list(values)
    if lowered == "createobject":
        return {values[i]: values[i + 1] for i in range(0, len(values), 2)}
    if lowered == "join":
        return values[1].join(str(item) for item in values[0])
    if lowered == "concat":
        if values and isinstance(values[0], list):
            result = []
            for value in values:
                result.extend(value)
            return result
        return "".join(str(value) for value in values)
    if lowered == "format":
        return _format(values[0], values[1:])
    if lowered == "length":
        return len(values[0])
    if lowered == "range":
        return list(range(values[0], values[0] + values[1]))
    if lowered == "equals":
        return values[0] == values[1]
    if lowered == "greater":
        return values[0] > values[1]
    if lowered == "not":
        return not values[0]
    if lowered == "empty":
        return len(values[0]) == 0
    if lowered == "add":
        return values[0] + values[1]
    if lowered == "sub":
        return values[0] - values[1]
    if lowered == "mod":
        return values[0] % values[1]
    if lowered == "base64":
        return base64.b64encode(values[0].encode()).decode()
    if lowered == "string":
        if isinstance(values[0], str):
            return values[0]
        # ARM's string() of an object is compact JSON with sorted-insertion order.
        return json.dumps(values[0], separators=(",", ":"))
    if lowered == "tolower":
        return values[0].lower()
    if lowered == "toupper":
        return values[0].upper()
    if lowered == "startswith":
        return values[0].startswith(values[1])
    if lowered == "replace":
        return values[0].replace(values[1], values[2])
    if lowered == "substring":
        start = values[1]
        return values[0][start:start + values[2]] if len(values) > 2 else values[0][start:]
    if lowered == "uri":
        base, relative = values[0], values[1]
        if relative == "/":
            return base.rstrip("/") + "/"
        return base.rstrip("/") + "/" + relative.lstrip("/")
    raise ArmError(f"{name}() is not implemented")


def evaluate(expression, parameters=None, variables=None, copy_index=None):
    """Evaluate one ARM template expression.

    `expression` may be an `[...]`-wrapped expression or a plain value, exactly
    as it appears in a template. Anything that is not a string, or a string
    without the brackets, is returned unchanged — which is how ARM reads a
    literal too.
    """
    if not isinstance(expression, str):
        return expression
    if not (expression.startswith("[") and expression.endswith("]")):
        return expression
    node = _Parser(_tokenize(expression[1:-1])).parse()
    return _evaluate_node(node, _Context(parameters or {}, variables or {}, copy_index))
