#' Extracts XML nodes and text strings matched by XML search
#'
#' @param xml An XML node list.
#' @param xpath An XPath to search xml nodes.
#' @return A list of `xml_nodes` and `text`.
#' @keywords internal
extract_xml_and_text <- function(xml, xpath) {
  xml_nodes <- xml2::xml_find_all(xml, xpath)
  text <- lintr::get_r_string(xml_nodes)

  is_module_path <- function(s) {
    grepl("/", s)
  }

  text <- lapply(text, function(t) {
    if (is_module_path(t)) {
      t
    } else {
      gsub("[`'\"]", "", t)
    }
  })
  text <- unlist(as.character(text))

  list(
    xml_nodes = xml_nodes,
    text = text
  )
}

#' Get locally declared/defined functions
#'
#' @param xml An XML node list.
#' @return A list of `xml_nodes` and `text`.
#' @keywords internal
get_declared_functions <- function(xml) {
  xpath_function_assignment <- "
  //expr[
      (LEFT_ASSIGN or EQ_ASSIGN) and ./expr[2][FUNCTION or OP-LAMBDA]
    ]
    /expr[1]/SYMBOL
  | //expr_or_assign_or_help[EQ_ASSIGN and ./expr[2][FUNCTION or OP-LAMBDA]]
  | //equal_assign[EQ_ASSIGN and ./expr[2][FUNCTION or OP-LAMBDA]]
  | //SYMBOL_FUNCTION_CALL[text() = 'assign']/parent::expr[
      ./following-sibling::expr[2][FUNCTION or OP-LAMBDA]
    ]
    /following-sibling::expr[1]/STR_CONST
  "

  extract_xml_and_text(xml, xpath_function_assignment)
}

#' Get locally declared/defined data objects
#'
#' @param xml An XML node list
#' @return A list of `xml_nodes` and `text`.
#' @keywords internal
get_declared_objects <- function(xml) {
  xpath_object_assignment <- "
  //expr[LEFT_ASSIGN]/expr[1]/SYMBOL[1 and not(preceding-sibling::OP-DOLLAR)] |
  //equal_assign/expr[1]/SYMBOL[1] |
  //expr_or_assign_or_help/expr[1]/SYMBOL[1] |
  //expr[expr[1][SYMBOL_FUNCTION_CALL/text()='assign']]/expr[2]/* |
  //expr[expr[1][SYMBOL_FUNCTION_CALL/text()='setMethod']]/expr[2]/*
  "

  extract_xml_and_text(xml, xpath_object_assignment)
}

#' Get functions called in current source file
#'
#' Will not return `package::function()` form. [namespaced_function_calls()] is responsible for
#' checking `package_function()` use.
#'
#' @param xml An XML node list
#' @return A list of `xml_nodes` and `text`.
#' @keywords internal
get_function_calls <- function(xml) {
  xpath_box_function_calls <- "
  //expr[
    SYMBOL_FUNCTION_CALL and
    not(NS_GET) and
    not(SYMBOL_PACKAGE)
  ]
  "

  # lintr::get_r_string throws an error when seeing SYMBOL %>%
  xml_nodes <- xml2::xml_find_all(xml, xpath_box_function_calls)
  text <- xml2::xml_text(xml_nodes, trim = TRUE)
  r6_refs <- internal_r6_refs(text)

  xml_nodes <- xml_nodes[!r6_refs]
  text <- text[!r6_refs]
  text <- gsub("[`'\"]", "", text)

  if (length(xml_nodes) > 0) {
    replacement_paths <- get_replacement_call_paths(xml)
    if (length(replacement_paths$setter_only) > 0 ||
          length(replacement_paths$getter_and_setter) > 0) {
      node_paths <- xml2::xml_path(xml_nodes)
      is_setter_only <- node_paths %in% replacement_paths$setter_only
      text[is_setter_only] <- paste0(text[is_setter_only], "<-")

      is_getter_and_setter <- node_paths %in% replacement_paths$getter_and_setter
      if (any(is_getter_and_setter)) {
        extra_idx <- which(is_getter_and_setter)
        xml_nodes <- unclass(xml_nodes)[c(seq_along(xml_nodes), extra_idx)]
        text <- c(text, paste0(text[extra_idx], "<-"))
      }
    }
  }

  list(
    xml_nodes = xml_nodes,
    text = text
  )
}

#' Identify replacement function call XML paths from assignments
#'
#' @param xml An XML node list.
#' @return A list with character vectors `setter_only` and `getter_and_setter`.
#' @keywords internal
get_replacement_call_paths <- function(xml) {
  xpath_targets <- "
  //*[LEFT_ASSIGN[text() != ':='] or EQ_ASSIGN]/expr[1][.//SYMBOL_FUNCTION_CALL]
  | //*[RIGHT_ASSIGN]/expr[2][.//SYMBOL_FUNCTION_CALL]
  "
  targets <- xml2::xml_find_all(xml, xpath_targets)

  if (length(targets) == 0) {
    return(list(setter_only = character(), getter_and_setter = character()))
  }

  walked <- lapply(targets, walk_replacement_target)

  list(
    setter_only = unlist(lapply(walked, `[[`, "setter_only"), use.names = FALSE),
    getter_and_setter = unlist(lapply(walked, `[[`, "getter_and_setter"), use.names = FALSE)
  )
}

#' Walk a single assignment target expression for replacement function calls
#'
#' @param target An XML node representing the target side of an assignment.
#' @return A list with character vectors `setter_only` and `getter_and_setter`.
#' @keywords internal
walk_replacement_target <- function(target) {
  setter_only <- character()
  getter_and_setter <- character()
  current <- target
  is_top <- TRUE
  xpath_fn <- paste(
    "./expr[1][SYMBOL_FUNCTION_CALL and not(NS_GET)",
    "and not(SYMBOL_PACKAGE) and not(OP-DOLLAR)]"
  )
  xpath_first_arg <- paste0(
    "./expr[preceding-sibling::OP-LEFT-PAREN",
    " and not(preceding-sibling::OP-COMMA)][1]"
  )
  xpath_accessor <- "./*[self::OP-LEFT-BRACKET or self::LBB or self::OP-DOLLAR or self::OP-AT]"

  while (!inherits(current, "xml_missing")) {
    call_target <- xml2::xml_find_first(current, "./expr[following-sibling::OP-LEFT-PAREN]")
    if (!inherits(call_target, "xml_missing")) {
      fn_expr <- xml2::xml_find_first(current, xpath_fn)
      if (!inherits(fn_expr, "xml_missing")) {
        fn_path <- xml2::xml_path(fn_expr)
        if (is_top) {
          setter_only <- c(setter_only, fn_path)
        } else {
          getter_and_setter <- c(getter_and_setter, fn_path)
        }
      }
      current <- xml2::xml_find_first(current, xpath_first_arg)
      is_top <- FALSE
    } else if (!inherits(xml2::xml_find_first(current, xpath_accessor), "xml_missing")) {
      current <- xml2::xml_find_first(current, "./expr[1]")
      is_top <- FALSE
    } else {
      break
    }
  }

  list(
    setter_only = setter_only,
    getter_and_setter = getter_and_setter
  )
}

#' Get specials called in current source file
#'
#' @param xml An XML node list
#' @return A list of `xml_nodes` and `text`.
#' @keywords internal
get_special_calls <- function(xml) {
  xpath_box_special_calls <- "
  //SPECIAL
  "

  # lintr::get_r_string throws an error when seeing SYMBOL %>%
  xml_nodes <- xml2::xml_find_all(xml, xpath_box_special_calls)
  text <- xml2::xml_text(xml_nodes, trim = TRUE)
  r6_refs <- internal_r6_refs(text)

  xml_nodes <- xml_nodes[!r6_refs]
  text <- text[!r6_refs]

  list(
    xml_nodes = xml_nodes,
    text = text
  )
}

#' Get objects called in current source file.
#'
#' This ignores objects to the left of `<-`, `=`, `%<-%` as these are assignments.
#'
#' @param xml An XML node list
#' @return a list of `xml_nodes` and `text`.
#' @keywords internal
get_object_calls <- function(xml) {
  xpath_object_calls <- "
  //expr[
    ./SYMBOL and
    not(
      following-sibling::LEFT_ASSIGN or
      following-sibling::EQ_ASSIGN or
      parent::expr[
        following-sibling::SPECIAL[text() = '%<-%']
      ] or
      ancestor::expr/expr[
        SYMBOL_PACKAGE and
        NS_GET and
        SYMBOL_FUNCTION_CALL
      ]
    )
  ]
  "

  xml_object_calls <- xml2::xml_find_all(xml, xpath_object_calls)
  text <- xml2::xml_text(xml_object_calls, trim = TRUE)
  text <- gsub("[`'\"]", "", text)

  list(
    xml_nodes = xml_object_calls,
    text = text
  )
}

#' Get objects names in function signatures from all functions in current source file
#'
#' @description
#' This is a brute-force extraction of `SYMBOL_FORMALS` and is not scope-aware.
#'
#' @param xml An XML node list
#' @return a list of `xml_nodes` and `text`.
#' @keywords internal
get_function_signature_objs <- function(xml) {
  xpath_all_func_sig_objs <- "//SYMBOL_FORMALS"
  extract_xml_and_text(xml, xpath_all_func_sig_objs)
}

internal_r6_refs <- function(func_list) {
  r6_refs <- "self|private\\$.+"
  grepl(r6_refs, func_list)
}

#' Get the output object names of the destructure (`rhino::%<-%`) assignment operator.
#'
#' @description
#' This is a naive search for the `SYMBOLS` within a `c()` as the first expression before
#' the `%<-%`. For example: `c(x, y, z) %<-% ...`.
#'
#' @param xml An XML node list
#' @return a list of `xml_nodes` and `text`
#' @keywords internal
get_destructure_objects <- function(xml) {
  xpath_destructure_objects <- "
  //expr[
    SPECIAL[text() = '%<-%']
  ]
  /expr[1 and ./expr/SYMBOL_FUNCTION_CALL[text() = 'c']]
  //SYMBOL
  "

  extract_xml_and_text(xml, xpath_destructure_objects)
}
