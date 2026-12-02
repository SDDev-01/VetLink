package com.vetlink.mascota.controller;

import com.vetlink.cita.repository.CitaRepository;
import com.vetlink.historial.service.PacientesVeterinarioService;
import com.vetlink.mascota.dto.MascotaForm;
import com.vetlink.mascota.model.Mascota;
import com.vetlink.mascota.repository.EspecieRepository;
import com.vetlink.mascota.repository.RazaRepository;
import com.vetlink.mascota.service.MascotaService;
import com.vetlink.security.VetlinkUserPrincipal;
import com.vetlink.usuario.controller.DashboardController;
import com.vetlink.usuario.model.Tutor;
import com.vetlink.usuario.repository.TutorRepository;
import jakarta.validation.Valid;
import org.springframework.security.access.AccessDeniedException;
import org.springframework.security.core.annotation.AuthenticationPrincipal;
import org.springframework.stereotype.Controller;
import org.springframework.ui.Model;
import org.springframework.validation.BindingResult;
import org.springframework.web.bind.annotation.*;

/** RF0001/RF0002/RF0004 para el rol RECEPCIONISTA: registra y actualiza mascotas
 *  en nombre de un dueño ya existente en el sistema (los dueños no dejan de ser
 *  quienes las poseen; la recepcionista solo captura los datos por ellos). */
@Controller
@RequestMapping("/recepcion/mascotas")
public class RecepcionMascotaController {

    private final MascotaService mascotaService;
    private final EspecieRepository especieRepository;
    private final RazaRepository razaRepository;
    private final TutorRepository tutorRepository;
    private final CitaRepository citaRepository;
    private final com.vetlink.mascota.service.GestionMascotaService gestion;
    private final com.vetlink.mascota.service.RazaCatalogoService catalogoRazas;
    private final PacientesVeterinarioService busquedaCedula;

    public RecepcionMascotaController(MascotaService mascotaService,
                                       EspecieRepository especieRepository, RazaRepository razaRepository,
                                       TutorRepository tutorRepository, CitaRepository citaRepository,
                                       com.vetlink.mascota.service.GestionMascotaService gestion,
                                       com.vetlink.mascota.service.RazaCatalogoService catalogoRazas,
                                       PacientesVeterinarioService busquedaCedula) {
        this.gestion = gestion;
        this.catalogoRazas = catalogoRazas;
        this.busquedaCedula = busquedaCedula;
        this.mascotaService = mascotaService;
        this.especieRepository = especieRepository;
        this.razaRepository = razaRepository;
        this.tutorRepository = tutorRepository;
        this.citaRepository = citaRepository;
    }

    @GetMapping
    public String listar(@AuthenticationPrincipal VetlinkUserPrincipal principal,
                          @RequestParam(name = "cedula", required = false) String cedula, Model model) {
        cargarShell(model, principal);
        Integer idVeterinaria = principal.getUsuario().getRecepcionista().getVeterinaria().getIdVeterinaria();
        // Búsqueda por cédula del dueño, siempre dentro de las mascotas de esta clínica.
        var resultado = busquedaCedula.buscarEnVeterinaria(idVeterinaria, cedula);
        model.addAttribute("mascotas", resultado.pacientes());
        model.addAttribute("busqueda", resultado);
        model.addAttribute("cedulaIngresada", cedula == null ? "" : cedula.strip());
        model.addAttribute("cedulaMin", PacientesVeterinarioService.CEDULA_MIN);
        model.addAttribute("cedulaMax", PacientesVeterinarioService.CEDULA_MAX);
        return "recepcion/mascotas/lista";
    }

    @GetMapping("/nueva")
    public String nuevaForm(@AuthenticationPrincipal VetlinkUserPrincipal principal,
                            @RequestParam(required = false) String buscarDuenio, Model model) {
        cargarShell(model, principal);
        cargarCatalogos(model);
        // VL-06: en vez de listar todos los dueños, se busca uno por documento o correo.
        if (buscarDuenio != null && !buscarDuenio.isBlank()) {
            model.addAttribute("buscarDuenio", buscarDuenio.trim());
            tutorRepository.buscarPorDocumentoOCorreo(buscarDuenio)
                    .ifPresentOrElse(t -> model.addAttribute("duenioEncontrado", t.getUsuario()),
                            () -> model.addAttribute("duenioNoEncontrado",
                                    "No hay un dueño registrado con ese documento o correo"));
        }
        model.addAttribute("form", new MascotaForm());
        return "recepcion/mascotas/formulario";
    }

    @PostMapping("/nueva")
    public String crear(@AuthenticationPrincipal VetlinkUserPrincipal principal,
                         @Valid @ModelAttribute("form") MascotaForm form, BindingResult result,
                         @RequestParam Integer idTutor, Model model) {
        if (form.getIdRaza() == null && !form.usaRazaPersonalizada()) {
            result.rejectValue("idRaza", "raza.requerida", "Selecciona una raza (si no está en la lista, elige «Otra»)");
        }
        if (result.hasErrors()) {
            recargarNueva(model, principal, idTutor);
            return "recepcion/mascotas/formulario";
        }
        try {
            // VL-06: el id llega del navegador; debe ser un dueño real.
            if (!tutorRepository.existsById(idTutor)) {
                throw new IllegalArgumentException("Dueño no válido");
            }
            mascotaService.crear(form, idTutor);
        } catch (RuntimeException e) {
            recargarNueva(model, principal, idTutor);
            model.addAttribute("errorGeneral", e.getMessage());
            return "recepcion/mascotas/formulario";
        }
        return "redirect:/recepcion/mascotas?creada";
    }

    private void recargarNueva(Model model, VetlinkUserPrincipal principal, Integer idTutor) {
        cargarShell(model, principal);
        cargarCatalogos(model);
        tutorRepository.findById(idTutor).ifPresent(t -> model.addAttribute("duenioEncontrado", t.getUsuario()));
    }

    /** Ficha de consulta: la recepción ve los datos y solo puede actualizar el peso. */
    @GetMapping({"/{id}", "/{id}/editar"})
    public String ver(@PathVariable Integer id, @AuthenticationPrincipal VetlinkUserPrincipal principal, Model model) {
        verificarPacienteDeMiClinica(id, principal);
        cargarShell(model, principal);
        Mascota mascota = mascotaService.buscarPorId(id);
        model.addAttribute("mascota", mascota);
        model.addAttribute("eventos", gestion.eventos(id).stream()
                .filter(e -> "PESO_ACTUALIZADO".equals(e.getTipo())).toList());
        return "recepcion/mascotas/ficha";
    }

    /** Único dato que modifica la recepción: el peso (valor positivo; queda quién y cuándo). */
    @PostMapping("/{id}/peso")
    public String actualizarPeso(@PathVariable Integer id, @RequestParam(required = false) String peso,
                                 @AuthenticationPrincipal VetlinkUserPrincipal principal,
                                 org.springframework.web.servlet.mvc.support.RedirectAttributes ra) {
        verificarPacienteDeMiClinica(id, principal);
        try {
            Double valor = peso == null || peso.isBlank() ? null : Double.valueOf(peso.replace(',', '.'));
            gestion.actualizarPeso(id, valor, principal.getUsuario());
            ra.addFlashAttribute("mensajeOk", "Peso actualizado.");
        } catch (NumberFormatException e) {
            ra.addFlashAttribute("errorGeneral", "Ingresa un peso mayor que cero");
        } catch (IllegalArgumentException | IllegalStateException e) {
            ra.addFlashAttribute("errorGeneral", e.getMessage());
        }
        return "redirect:/recepcion/mascotas/" + id;
    }

    /** Cualquier otro cambio de datos queda bloqueado para recepción. */
    @PostMapping("/{id}/editar")
    public String editar(@PathVariable Integer id) {
        throw new AccessDeniedException("Recepción solo puede actualizar el peso de la mascota.");
    }

    /** VL-02: la recepcionista solo trabaja con mascotas que tienen o tuvieron cita en su clínica. */
    private void verificarPacienteDeMiClinica(Integer idMascota, VetlinkUserPrincipal principal) {
        Integer miClinica = principal.getUsuario().getRecepcionista().getVeterinaria().getIdVeterinaria();
        if (!citaRepository.existsByMascota_IdMascotaAndVeterinaria_IdVeterinaria(idMascota, miClinica)) {
            throw new AccessDeniedException("Esta mascota no es paciente de tu clínica");
        }
    }

    private void cargarShell(Model model, VetlinkUserPrincipal principal) {
        model.addAttribute("usuario", principal.getUsuario());
        model.addAttribute("seccionActiva", "mascotas");
        model.addAttribute("navItems", DashboardController.navRecepcionista());
    }

    private void cargarCatalogos(Model model) {
        model.addAttribute("especies", especieRepository.findAll().stream()
                .sorted(java.util.Comparator.comparing(com.vetlink.mascota.model.Especie::getNombreEspecie)).toList());
        model.addAttribute("razas", catalogoRazas.todasOrdenadas());
    }
}
