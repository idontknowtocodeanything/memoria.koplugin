# Memória

Plugin para o [KOReader](https://github.com/koreader/koreader), feito para o Kindle Basic 3. Funciona sozinho, sem outros plugins.

- Mostra quanta memória sobra no aparelho.
- Registra quando o KOReader fecha sem avisar.
- Limpa a memória alguns segundos depois de abrir ou fechar um livro. Durante a leitura de um EPUB não há o que liberar.

**Instalar:** copie os arquivos `.lua` para `koreader/plugins/memoria.koplugin` e reinicie o KOReader.
**Atualizar:** Ferramentas › Mais ferramentas › Memória › Procurar atualização.

Para publicar uma versão: mude `version` em `_meta.lua`, rode `./publicar.sh` e envie tudo junto.
