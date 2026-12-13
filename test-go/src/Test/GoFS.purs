module Test.GoFS
  ( listDir
  , readTextFile
  , utf8ByteLength
  , fnv1a32
  ) where

import Effect (Effect)

foreign import listDir :: String -> Effect (Array String)
foreign import readTextFile :: String -> Effect String
foreign import utf8ByteLength :: String -> Int
foreign import fnv1a32 :: String -> Number
