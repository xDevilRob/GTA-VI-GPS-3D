# GPS 3D Navigation · v0.1.0-beta.2

## Português

Faixa sobreposta ao cenário que segue a rota original do GPS. Quatro estilos: Faixa contínua, Setas Motorsport, Minimalista e Segmentado.

**Ambiente observado:** Windows, VISE 0.4.0 com runtime Luau, VISE Menu e módulo `scripts/lib/menu_bridge.luau` fornecido pelo host. O log local identificou a build 1.0.2.1. A autorização desse ambiente não foi confirmada. A Rockstar anunciou o lançamento para PS5 e Xbox Series X|S. Compatibilidade com as edições comerciais, outras builds e versões do Windows não foi verificada.

Em um ambiente autorizado e compatível, feche o jogo, copie a pasta `scripts` do ZIP para a raiz do host VISE, mesclando as pastas, e abra o jogo. Preserve uma cópia de scripts existentes antes de substituí-los. Use F4 na configuração observada, selecione **Extensions & Custom Menus → GPS 3D Navigation** e defina um destino no mapa. Para desinstalar, retire apenas `scripts/gps3d_gps_route.luau` e `scripts/lib/route_provider.luau`, ou restaure suas cópias anteriores. Preserve o módulo compartilhado do VISE.

Selecione um dos quatro estilos pelo nome. Use **Cor anterior** e **Cor seguinte >** para percorrer as 12 cores. Os controles **+ / −** ajustam intensidade, opacidade, largura, tamanho e espaçamento das setas, alcance e fade. Há opções de contorno, exibição somente no veículo e ativação. **Restaurar padroes** repõe os valores iniciais. As preferências são salvas pelo armazenamento do VISE.

A intensidade modifica a cor, sem bloom real. A oclusão por colisão é aproximada. O alcance máximo é de 140 m. O usuário confirmou o funcionamento do menu na revisão anterior. O log confirmou o carregamento da revisão da paleta. A interação com a paleta não foi verificada em jogo nesta preparação.

## English

GPS 3D Navigation overlays the original GPS route using four styles: continuous ribbon, Motorsport-style chevrons, minimal line and segmented ribbon.

The observed setup used Windows, VISE 0.4.0 with Luau, VISE Menu, and the host-provided `scripts/lib/menu_bridge.luau`. The local log identified build 1.0.2.1. Authorization for that setup has not been verified. Rockstar announced launch availability for PS5 and Xbox Series X|S. Retail compatibility, other builds and Windows versions remain untested.

On an authorized, compatible installation, close the game, merge the ZIP's `scripts` folder into the VISE host root, and launch the game. Back up existing scripts before replacing them. With the observed configuration, press F4 and select **Extensions & Custom Menus → GPS 3D Navigation**, then set a waypoint. To uninstall, remove only `scripts/gps3d_gps_route.luau` and `scripts/lib/route_provider.luau` or restore prior copies. Keep the shared VISE module.

Pick a style by name. **Cor anterior** selects the previous color and **Cor seguinte >** selects the next preset. Use **+ / −** to adjust brightness, opacity, width, arrow size and spacing, range and fade. The menu also has outline, vehicle-only and enable toggles. **Restaurar padroes** restores defaults. VISE saves preferences automatically.

Brightness adjusts color without real bloom. Collision-based occlusion is approximate. Maximum range is 140 m. The owner verified the preceding menu revision in game, and the local log confirms the palette revision loaded. Palette interaction was not tested in game during packaging.

[Rockstar launch announcement](https://www.rockstargames.com/newswire/article/39akk424a9oo53/grand-theft-auto-vi-now-available)

## Solução de problemas / Troubleshooting

- **O submenu não aparece / Missing submenu:** reabra **Extensions & Custom Menus** e confira no log do VISE a mensagem `GPS 3D Navigation registered in Extensions & Custom Menus`. Confira se o VISE Menu e o módulo compartilhado `scripts/lib/menu_bridge.luau` estão instalados pelo host. / Reopen **Extensions & Custom Menus**, check for that registration message, and verify the host provides VISE Menu and the shared bridge module.
- **O submenu aparece, mas não há faixa / Menu visible, route missing:** marque um destino, volte à condução e confira **Ativar GPS 3D** e **Somente no veiculo**. O mod oculta a faixa durante menus. / Set a waypoint, return to gameplay, and check the enable and vehicle-only toggles. The ribbon is hidden while menus are open.
- **Instalação incompleta / Incomplete installation:** confira se a pasta extraída não criou `scripts/scripts`. O script principal fica em `scripts/` e o provedor em `scripts/lib/`. / Check for a nested `scripts/scripts` folder. The main script belongs in `scripts/`, and the provider belongs in `scripts/lib/`.

O pacote contém apenas os scripts do projeto e o guia. O VISE, seus módulos compartilhados e o jogo são dependências externas. / The package contains the project scripts and quick guide. VISE, its shared modules, and the game are external dependencies.
