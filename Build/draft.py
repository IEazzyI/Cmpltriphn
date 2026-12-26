import json,urllib.request,zipfile,io,re,pathlib
import ctranslate2,sentencepiece
def read(url):return urllib.request.urlopen(url,timeout=90).read()
import subprocess
from huggingface_hub import snapshot_download
path=snapshot_download("Helsinki-NLP/opus-mt-en-ru",revision="bb09c99d180016eac6819df3dae68edb1690fdee",allow_patterns=["*.json","*.spm","pytorch_model.bin"])
ctranslate2.converters.TransformersConverter(path).convert("/tmp/ct",quantization="int8")
sp=sentencepiece.SentencePieceProcessor(model_file=path+"/source.spm")
ru=sentencepiece.SentencePieceProcessor(model_file=path+"/target.spm")
model=ctranslate2.Translator("/tmp/ct",compute_type="int8",intra_threads=3)
rows=json.load(open('Build/rows.json'))
for start in range(0,len(rows),32):
    batch=rows[start:start+32]
    out=model.translate_batch([sp.encode(x,out_type=str)+['</s>'] for x in batch],beam_size=2,max_decoding_length=240,max_input_length=500,no_repeat_ngram_size=5)
    for n,h in enumerate(out):print('RUROW',start+n,json.dumps(ru.decode(h.hypotheses[0]),ensure_ascii=False))
