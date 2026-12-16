# Votação do melhor prato da ceia

Página para os convidados votarem no melhor prato salgado e no melhor doce da ceia de Natal, cada um no próprio celular.

- `index.html`: a página (votação para os convidados; `#admin` no fim do link abre a área da Giu, com PIN).
- `migration.sql`: cria as tabelas e funções num projeto Supabase separado (`votacao-natal`). Serve para reativar no próximo Natal.

Os dados ficam no Supabase do projeto `votacao-natal`, separado de qualquer outro app.
