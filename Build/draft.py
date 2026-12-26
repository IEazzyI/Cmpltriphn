import json,urllib.request,zipfile,io,re,pathlib
import ctranslate2,sentencepiece
def read(url):return urllib.request.urlopen(url,timeout=90).read()
index=json.loads(read("https://raw.githubusercontent.com/argosopentech/argospm-index/main/index.json"))
item=next(i for i in index if i["from_code"]=="en" and i["to_code"]=="ru" and i.get('type','translate')=='translate')
print(item)
url=next(u for u in item['links'] if u.startswith('https://'))
zipfile.ZipFile(io.BytesIO(read(url))).extractall('/tmp/model')
root=next(pathlib.Path('/tmp/model').rglob('sentencepiece.model')).parent
sp=sentencepiece.SentencePieceProcessor(model_file=str(root/'sentencepiece.model'))
model=ctranslate2.Translator(str(root/'model'),compute_type='int8',intra_threads=3)
rows=json.load(open('Build/rows.json'))
for start in range(0,len(rows),32):
    batch=rows[start:start+32]
    out=model.translate_batch([sp.encode(x,out_type=str) for x in batch],beam_size=2,max_decoding_length=600,max_input_length=600)
    for n,h in enumerate(out):print('RUROW',start+n,json.dumps(sp.decode(h.hypotheses[0]),ensure_ascii=False))
