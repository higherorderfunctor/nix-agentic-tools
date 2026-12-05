"""Serialize a small sparse model with distinct features for test vocabulary."""

import sys

import numpy as np
from model2vec.sparse import SparseStaticModel
from scipy.sparse import eye
from tokenizers import Tokenizer, models, pre_tokenizers

words = ["[UNK]", "[PAD]", "alpha", "beta", "gamma", "def", "return", "guide", "install", "config", "worker"]
tokenizer = Tokenizer(models.WordLevel(vocab={word: index for index, word in enumerate(words)}, unk_token="[UNK]"))
tokenizer.pre_tokenizer = pre_tokenizers.Whitespace()
vectors = eye(len(words), dtype=np.float32, format="csr")
SparseStaticModel(vectors, tokenizer, k1=1.2, norm_coefficient=0.5, length_exponent=0.5).save_pretrained(sys.argv[1])
