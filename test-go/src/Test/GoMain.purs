module Test.GoMain (main) where

import Prelude

import Data.Array as Array
import Data.Array.NonEmpty as NEA
import Data.Either (Either(..))
import Data.Foldable (foldMap, for_)
import Data.Int as Int
import Data.Map (Map)
import Data.Map as Map
import Data.Maybe (Maybe(..), fromMaybe)
import Data.Monoid (power)
import Data.Number as Number
import Data.Set as Set
import Data.String (Pattern(..))
import Data.String as String
import Data.String.Regex (Regex)
import Data.String.Regex as Regex
import Data.String.Regex.Flags (global)
import Data.String.Regex.Unsafe (unsafeRegex)
import Data.Tuple (Tuple(..))
import Dodo (PrintOptions, twoSpaces)
import Dodo as Dodo
import Effect (Effect)
import Effect.Console as Console
import Effect.Exception (throw)
import Effect.Ref as Ref
import PureScript.CST (RecoveredParserResult(..), parseModule)
import PureScript.CST.Errors (printParseError)
import PureScript.CST.Types (Comment(..), LineFeed, Module(..), ModuleHeader(..))
import Test.GoFS as GoFS
import Test.Printer as PrinterTest
import Tidy (class FormatError, FormatOptions, ImportSortOption(..), ImportWrapOption(..), TypeArrowOption(..), UnicodeOption(..), defaultFormatOptions)
import Tidy as Tidy
import Tidy.Operators (parseOperatorTable)
import Tidy.Operators.Defaults (defaultOperators)
import Tidy.Precedence (PrecedenceMap)
import Tidy.Printer as Printer

type FormatDirective e a =
  { printOptions :: PrintOptions
  , formatOptions :: FormatOptions e a
  }

type CliOptions =
  { importSort :: ImportSortOption
  , importWrap :: ImportWrapOption
  , indent :: Int
  , operatorsFile :: Maybe String
  , ribbon :: Number
  , typeArrowPlacement :: TypeArrowOption
  , unicode :: UnicodeOption
  , width :: Maybe Int
  }

directiveRegex :: Regex
directiveRegex = unsafeRegex "\\n-- @format .+\\n" global

defaultFormat :: forall e a. FormatError e => FormatDirective e a
defaultFormat =
  { printOptions: twoSpaces { pageWidth = top :: Int }
  , formatOptions: defaultFormatOptions
  }

defaultCliOptions :: CliOptions
defaultCliOptions =
  { importSort: ImportSortSource
  , importWrap: ImportWrapSource
  , indent: 2
  , operatorsFile: Nothing
  , ribbon: 1.0
  , typeArrowPlacement: TypeArrowFirst
  , unicode: UnicodeSource
  , width: Nothing
  }

parseCliTokens :: Array String -> Either String CliOptions
parseCliTokens = go defaultCliOptions <<< Array.concatMap splitEq
  where
  splitEq :: String -> Array String
  splitEq tok = case String.indexOf (Pattern "=") tok of
    Just idx | String.take 2 tok == "--" ->
      [ String.take idx tok, String.drop (idx + 1) tok ]
    _ -> [ tok ]

  go :: CliOptions -> Array String -> Either String CliOptions
  go acc tokens = case Array.uncons tokens of
    Nothing -> Right acc
    Just { head, tail } -> case head of
      "" -> go acc tail
      "--import-sort-source" -> go (acc { importSort = ImportSortSource }) tail
      "-iss" -> go (acc { importSort = ImportSortSource }) tail
      "--import-sort-ide" -> go (acc { importSort = ImportSortIde }) tail
      "-isi" -> go (acc { importSort = ImportSortIde }) tail
      "--import-wrap-source" -> go (acc { importWrap = ImportWrapSource }) tail
      "-iws" -> go (acc { importWrap = ImportWrapSource }) tail
      "--import-wrap-auto" -> go (acc { importWrap = ImportWrapAuto }) tail
      "-iwa" -> go (acc { importWrap = ImportWrapAuto }) tail
      "--arrow-first" -> go (acc { typeArrowPlacement = TypeArrowFirst }) tail
      "-af" -> go (acc { typeArrowPlacement = TypeArrowFirst }) tail
      "--arrow-last" -> go (acc { typeArrowPlacement = TypeArrowLast }) tail
      "-al" -> go (acc { typeArrowPlacement = TypeArrowLast }) tail
      "--unicode-source" -> go (acc { unicode = UnicodeSource }) tail
      "-us" -> go (acc { unicode = UnicodeSource }) tail
      "--unicode-always" -> go (acc { unicode = UnicodeAlways }) tail
      "-ua" -> go (acc { unicode = UnicodeAlways }) tail
      "--unicode-never" -> go (acc { unicode = UnicodeNever }) tail
      "-un" -> go (acc { unicode = UnicodeNever }) tail
      "--indent" -> parseIntArg (\n -> acc { indent = n }) tail
      "-i" -> parseIntArg (\n -> acc { indent = n }) tail
      "--width" -> parseIntArg (\n -> acc { width = Just n }) tail
      "-w" -> parseIntArg (\n -> acc { width = Just n }) tail
      "--ribbon" -> parseNumberArg (\n -> acc { ribbon = n }) tail
      "-r" -> parseNumberArg (\n -> acc { ribbon = n }) tail
      "--operators" -> case Array.uncons tail of
        Just { head: path, tail: rest } -> go (acc { operatorsFile = Just path }) rest
        Nothing -> Left "missing argument for --operators"
      "-o" -> case Array.uncons tail of
        Just { head: path, tail: rest } -> go (acc { operatorsFile = Just path }) rest
        Nothing -> Left "missing argument for -o"
      other -> Left ("unknown format directive option: " <> other)

  parseIntArg :: (Int -> CliOptions) -> Array String -> Either String CliOptions
  parseIntArg update tail = case Array.uncons tail of
    Just { head: raw, tail: rest } -> case Int.fromString raw of
      Just n -> go (update n) rest
      Nothing -> Left ("invalid int argument: " <> raw)
    Nothing -> Left "missing int argument"

  parseNumberArg :: (Number -> CliOptions) -> Array String -> Either String CliOptions
  parseNumberArg update tail = case Array.uncons tail of
    Just { head: raw, tail: rest } -> case Number.fromString raw of
      Just n -> go (update n) rest
      Nothing -> Left ("invalid number argument: " <> raw)
    Nothing -> Left "missing number argument"

parseDirectivesFromModule
  :: forall e a
   . FormatError e
  => Module e
  -> { module :: Module e, directives :: Map String (FormatDirective e a) }
parseDirectivesFromModule (Module { header: ModuleHeader header, body }) =
  { module: moduleNoDirectives
  , directives
  }
  where
  directives :: Map String (FormatDirective e a)
  directives =
    Map.fromFoldable
      $ Array.mapMaybe parseOptionFromComment header.keyword.leadingComments

  moduleNoDirectives :: Module e
  moduleNoDirectives = do
    let
      strippedComments = stripFormatDirectives header.keyword.leadingComments
      headerNoDirectives = ModuleHeader $ header { keyword { leadingComments = strippedComments } }
    Module { header: headerNoDirectives, body }

  stripFormatDirectives :: Array (Comment LineFeed) -> Array (Comment LineFeed)
  stripFormatDirectives input = case Array.uncons input of
    Nothing -> []
    Just { head, tail } -> case parseOptionFromComment head of
      Nothing -> Array.cons head (stripFormatDirectives tail)
      Just _ -> case Array.uncons tail of
        Nothing -> []
        Just { head: Line _ _, tail: tail' } -> stripFormatDirectives tail'
        Just _ -> stripFormatDirectives tail

  parseOptionFromComment :: Comment LineFeed -> Maybe (Tuple String (FormatDirective e a))
  parseOptionFromComment = case _ of
    Comment original | String.contains (Pattern "@format") original -> do
      let input = String.split (Pattern " ") $ String.drop 11 $ String.trim original
      case parseCliTokens input of
        Left _ -> Nothing
        Right opts -> pure $ Tuple original (fromCliOptions opts)
    _ -> Nothing

  fromCliOptions :: CliOptions -> FormatDirective e a
  fromCliOptions opts =
    { printOptions:
        { indentUnit: power " " opts.indent
        , indentWidth: opts.indent
        , pageWidth: fromMaybe top opts.width
        , ribbonRatio: opts.ribbon
        }
    , formatOptions:
        { formatError: default.formatError
        , operators: default.operators
        , unicode: opts.unicode
        , typeArrowPlacement: opts.typeArrowPlacement
        , importSort: opts.importSort
        , importWrap: opts.importWrap
        }
    }
    where
    default :: FormatOptions e a
    default = defaultFormatOptions

operators :: PrecedenceMap
operators = parseOperatorTable defaultOperators

formatWith :: forall e a. PrintOptions -> FormatOptions e a -> Module e -> String
formatWith opts conf =
  Dodo.print Printer.plainText opts <<< Tidy.toDoc <<< Tidy.formatModule (conf { operators = operators })

runSnapshots :: String -> Effect { files :: Int, checks :: Int }
runSnapshots dir = do
  entries <- GoFS.listDir dir
  let
    names = Array.mapMaybe (String.stripSuffix (Pattern ".input")) entries
  when (Array.length names < 31) do
    throw ("Expected at least 31 snapshot files in " <> dir <> ", found " <> show (Array.length names))
  checksRef <- Ref.new 0
  for_ names \name -> do
    let
      inputPath = dir <> "/" <> name <> ".input"
      outputPath = dir <> "/" <> name <> ".output"
    input <- GoFS.readTextFile inputPath
    storedOutput <- GoFS.readTextFile outputPath
    case parseModule input of
      ParseSucceeded mod ->
        checkSnapshot checksRef name storedOutput mod
      ParseSucceededWithErrors mod _ ->
        checkSnapshot checksRef name storedOutput mod
      ParseFailed err ->
        throw
          ( "ParseFailed on snapshot " <> name <> ": "
              <> printParseError err.error
              <> " at "
              <> show (err.position.line + 1)
              <> ":"
              <> show (err.position.column + 1)
          )
  checks <- Ref.read checksRef
  pure { files: Array.length names, checks }
  where
  checkSnapshot :: forall e. FormatError e => Ref.Ref Int -> String -> String -> Module e -> Effect Unit
  checkSnapshot checksRef name storedOutput mod = do
    let
      inputModule = parseDirectivesFromModule mod
      formatModuleWith { printOptions, formatOptions } =
        formatWith printOptions formatOptions inputModule.module
      defaultFormatted = formatModuleWith defaultFormat
      snapshotOutputs =
        Array.cons (Tuple "Default formatting" defaultFormatted)
          $ map (\(Tuple s d) -> Tuple s (formatModuleWith d))
          $ Map.toUnfoldable inputModule.directives
      storedOutputDirectives =
        storedOutput
          # Regex.match directiveRegex
          # foldMap (NEA.toUnfoldable >>> Array.catMaybes)
          # map String.trim
          # Array.mapMaybe (\s -> if String.contains (Pattern "@format") s then Just s else Nothing)
      expectedDirectives = Set.toUnfoldable (Map.keys inputModule.directives)

    when (storedOutputDirectives /= expectedDirectives) do
      throw
        ( "Mismatched format directives in " <> name <> ": expected "
            <> show expectedDirectives
            <> ", got "
            <> show storedOutputDirectives
        )

    let savedSections = Regex.split directiveRegex storedOutput
    when (Array.length savedSections /= Array.length snapshotOutputs) do
      throw
        ( "Mismatched output section count in " <> name <> ": expected "
            <> show (Array.length snapshotOutputs)
            <> ", got "
            <> show (Array.length savedSections)
        )

    for_ (Array.zip snapshotOutputs savedSections) \(Tuple (Tuple directive actual) expected) -> do
      when (actual /= expected) do
        throw
          ( "Snapshot mismatch in " <> name <> " (" <> directive <> "): expected "
              <> show (GoFS.utf8ByteLength expected)
              <> " bytes, got "
              <> show (GoFS.utf8ByteLength actual)
              <> " bytes"
          )
      Ref.modify_ (_ + 1) checksRef

checkBenchmarkFixture :: String -> Effect Unit
checkBenchmarkFixture fixturePath = do
  source <- GoFS.readTextFile fixturePath
  formatted <- case parseModule source of
    ParseSucceeded parsed ->
      pure $ Dodo.print Printer.plainText
        { pageWidth: 80
        , ribbonRatio: 1.0
        , indentWidth: 2
        , indentUnit: "  "
        }
        (Tidy.toDoc (Tidy.formatModule defaultFormatOptions parsed))
    _ ->
      throw ("Failed to parse benchmark fixture: " <> fixturePath)
  let
    byteLen = GoFS.utf8ByteLength formatted
    checksum = GoFS.fnv1a32 formatted
    tenX = checksum * 10.0
  when (byteLen /= 14624) do
    throw ("Benchmark fixture byte length mismatch: expected 14624, got " <> show byteLen)
  when (tenX /= 32412660080.0) do
    throw ("Benchmark fixture checksum mismatch: expected 32412660080.0, got " <> show tenX)

  -- Verify Unicode literals and malformed input rejection.
  let unicodeSrc = "module Unicode where\n\nmessage = \"é λ 😀\"\n"
  case parseModule unicodeSrc of
    ParseSucceeded parsed -> do
      let out = Dodo.print Printer.plainText (twoSpaces { pageWidth = 80 }) (Tidy.toDoc (Tidy.formatModule defaultFormatOptions parsed))
      when (out /= unicodeSrc) do
        throw ("Unicode formatting mismatch: got " <> show out)
    _ ->
      throw "Failed to parse Unicode test module"

  case parseModule "module Broken where\nvalue = (\n" of
    ParseSucceeded _ -> throw "Expected parse error on malformed body"
    ParseSucceededWithErrors _ _ -> pure unit
    ParseFailed _ -> pure unit

  case parseModule "not a module" of
    ParseFailed _ -> pure unit
    _ -> throw "Expected ParseFailed on malformed header"

main :: Effect Unit
main = do
  PrinterTest.main
  Console.log "Tidy.Printer tests passed."
  { files, checks } <- runSnapshots "../test/snapshots"
  Console.log ("Snapshots passed: " <> show files <> " files (" <> show checks <> " checks).")
  checkBenchmarkFixture "../bench/fixture.purs"
  Console.log "Benchmark fixture oracle passed: 14624 bytes, 10x FNV-1a32 = 32412660080."
